//go:build with_gvisor

package corebridge

import (
	"context"
	"net"
	"net/netip"
	"runtime"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/metacubex/gvisor/pkg/tcpip"
	"github.com/metacubex/gvisor/pkg/tcpip/transport/tcp"
	"github.com/metacubex/mipstack"
	tun "github.com/metacubex/sing-tun"
	"github.com/metacubex/sing/common/buf"
	M "github.com/metacubex/sing/common/metadata"
	N "github.com/metacubex/sing/common/network"
)

type captureTunnelHandler struct {
	mu          sync.Mutex
	onNewConn   func(context.Context, net.Conn, M.Metadata) error
	lastSource  netip.AddrPort
	lastDest    netip.AddrPort
	connCount   atomic.Int64
	errorCount  atomic.Int64
	packetCount atomic.Int64
}

func (h *captureTunnelHandler) PrepareConnection(string, M.Socksaddr, M.Socksaddr, tun.DirectRouteContext, time.Duration) (tun.DirectRouteDestination, error) {
	return nil, tun.ErrDrop
}

func (h *captureTunnelHandler) NewConnection(ctx context.Context, conn net.Conn, metadata M.Metadata) error {
	h.mu.Lock()
	h.lastSource = metadata.Source.AddrPort()
	h.lastDest = metadata.Destination.AddrPort()
	cb := h.onNewConn
	h.mu.Unlock()
	h.connCount.Add(1)
	if cb != nil {
		return cb(ctx, conn, metadata)
	}
	_ = conn.Close()
	return nil
}

func (h *captureTunnelHandler) NewPacket(_ context.Context, _ netip.AddrPort, buffer *buf.Buffer, _ M.Metadata, _ func(N.PacketConn) N.PacketWriter) {
	h.packetCount.Add(1)
	buffer.Release()
}

func (h *captureTunnelHandler) NewError(context.Context, error) {
	h.errorCount.Add(1)
}

func TestGVisorPacketStackLifecycleAndInjection(t *testing.T) {
	flow, err := NewPacketFlow(16)
	if err != nil {
		t.Fatal(err)
	}
	handler := &captureTunnelHandler{}
	stack := newGVisorPacketStackWithMode(tun.StackOptions{
		Context: context.Background(),
		Tun:     flow,
		TunOptions: tun.Options{
			MTU:          DefaultTunnelMTU,
			Inet4Address: []netip.Prefix{netip.MustParsePrefix("198.18.0.1/30")},
		},
		Handler:     handler,
		ICMPTimeout: 5 * time.Second,
	}, flow, true).(*gvisorPacketStack)
	if stack.StackName() != "gvisor" {
		t.Fatalf("unexpected stack name: %s", stack.StackName())
	}
	if err := stack.Start(); err != nil {
		flow.Close()
		t.Fatal(err)
	}

	// 验证 iOS TCP 选项已按低内存配置生效。
	var twTimeout tcpip.TCPTimeWaitTimeoutOption
	if err := stack.ipStack.TransportProtocolOption(tcp.ProtocolNumber, &twTimeout); err != nil {
		t.Fatalf("read TCPTimeWaitTimeoutOption: %v", err)
	}
	if time.Duration(twTimeout) != gvisorIOSTimeWaitTimeout {
		t.Fatalf("expected TIME_WAIT timeout %v, got %v", gvisorIOSTimeWaitTimeout, time.Duration(twTimeout))
	}
	var lingerTimeout tcpip.TCPLingerTimeoutOption
	if err := stack.ipStack.TransportProtocolOption(tcp.ProtocolNumber, &lingerTimeout); err != nil {
		t.Fatalf("read TCPLingerTimeoutOption: %v", err)
	}
	if time.Duration(lingerTimeout) != gvisorIOSLingerTimeout {
		t.Fatalf("expected FIN_WAIT_2 linger timeout %v, got %v", gvisorIOSLingerTimeout, time.Duration(lingerTimeout))
	}

	// 广播包应原样回写到 outgoing 队列。
	broadcastPkt := makeIPv4Packet(40, [4]byte{255, 255, 255, 255})
	if err := flow.PushInput(broadcastPkt); err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithTimeout(t.Context(), time.Second)
	defer cancel()
	echoed, err := flow.PullOutputContext(ctx)
	if err != nil {
		t.Fatalf("expected broadcast echo: %v", err)
	}
	if len(echoed) != len(broadcastPkt) {
		t.Fatalf("unexpected echoed length: %d", len(echoed))
	}

	// 未启用 IPv6 时，IPv6 包应直接丢弃而不触发回写或异常。
	ipv6Pkt := make([]byte, 40)
	ipv6Pkt[0] = 0x60
	ipv6Pkt[6] = 6
	ipv6Pkt[8] = 0x20
	ipv6Pkt[24] = 0x20
	if err := flow.PushInput(ipv6Pkt); err != nil {
		t.Fatal(err)
	}
	time.Sleep(30 * time.Millisecond)

	flow.Close()
	if err := stack.Close(); err != nil {
		t.Fatal(err)
	}
}

func TestGVisorPacketStackTCPMetadataAndFastTimeWait(t *testing.T) {
	flow, err := NewPacketFlow(64)
	if err != nil {
		t.Fatal(err)
	}
	accepted := make(chan struct{}, 1)
	handler := &captureTunnelHandler{
		onNewConn: func(_ context.Context, conn net.Conn, _ M.Metadata) error {
			defer conn.Close()
			buf := make([]byte, 4)
			if _, err := conn.Read(buf); err != nil {
				return err
			}
			_, err := conn.Write([]byte("pong"))
			select {
			case accepted <- struct{}{}:
			default:
			}
			return err
		},
	}
	gStack := newGVisorPacketStackWithMode(tun.StackOptions{
		Context: context.Background(),
		Tun:     flow,
		TunOptions: tun.Options{
			MTU:          DefaultTunnelMTU,
			Inet4Address: []netip.Prefix{netip.MustParsePrefix("198.18.0.1/30")},
		},
		Handler:     handler,
		ICMPTimeout: 5 * time.Second,
	}, flow, true).(*gvisorPacketStack)
	if err := gStack.Start(); err != nil {
		flow.Close()
		t.Fatal(err)
	}
	defer func() {
		flow.Close()
		_ = gStack.Close()
	}()

	// 使用 mipstack 作为合成客户端，通过 PacketFlow 对接 gVisor。
	client, err := mipstack.New(mipstack.Config{
		LocalAddresses: []netip.Prefix{netip.MustParsePrefix("198.18.0.1/30")},
		MTU:            DefaultTunnelMTU,
	})
	if err != nil {
		t.Fatal(err)
	}
	if err := client.Start(); err != nil {
		t.Fatal(err)
	}
	defer client.Close()

	bridgeDone := make(chan struct{})
	go func() {
		defer close(bridgeDone)
		buffers := [][]byte{make([]byte, MaxPacketSize)}
		sizes := make([]int, 1)
		for {
			n, err := client.Read(buffers, sizes, 0)
			if n > 0 && sizes[0] > 0 {
				if pushErr := flow.PushInput(buffers[0][:sizes[0]]); pushErr != nil {
					return
				}
			}
			if err != nil {
				return
			}
		}
	}()
	go func() {
		for {
			pkt, err := flow.PullOutput()
			if err != nil {
				return
			}
			_, _ = client.Write([][]byte{pkt}, 0)
		}
	}()

	dialCtx, cancel := context.WithTimeout(t.Context(), 3*time.Second)
	defer cancel()
	dst := netip.MustParseAddrPort("203.0.113.10:443")
	conn, err := client.DialTCP(dialCtx, "tcp4", netip.AddrPort{}, dst)
	if err != nil {
		t.Fatalf("DialTCP through gVisor failed: %v", err)
	}
	if _, err := conn.Write([]byte("ping")); err != nil {
		_ = conn.Close()
		t.Fatalf("Write failed: %v", err)
	}
	reply := make([]byte, 4)
	if _, err := conn.Read(reply); err != nil {
		_ = conn.Close()
		t.Fatalf("Read failed: %v", err)
	}
	if string(reply) != "pong" {
		_ = conn.Close()
		t.Fatalf("unexpected reply: %q", string(reply))
	}
	_ = conn.Close()

	select {
	case <-accepted:
	case <-time.After(2 * time.Second):
		t.Fatal("handler did not complete TCP connection")
	}

	handler.mu.Lock()
	gotSrc := handler.lastSource
	gotDst := handler.lastDest
	handler.mu.Unlock()
	if gotSrc.Addr() != netip.MustParseAddr("198.18.0.1") {
		t.Fatalf("expected metadata.Source IP 198.18.0.1, got %v", gotSrc)
	}
	if gotDst != dst {
		t.Fatalf("expected metadata.Destination %v, got %v", dst, gotDst)
	}

	flow.Close()
	<-bridgeDone
}

func TestGVisorPacketStackEmergencyGoroutineBreaker(t *testing.T) {
	flow, err := NewPacketFlow(16)
	if err != nil {
		t.Fatal(err)
	}
	handler := &captureTunnelHandler{}
	gStack := newGVisorPacketStackWithMode(tun.StackOptions{
		Context: context.Background(),
		Tun:     flow,
		TunOptions: tun.Options{
			MTU:          DefaultTunnelMTU,
			Inet4Address: []netip.Prefix{netip.MustParsePrefix("198.18.0.1/30")},
		},
		Handler:     handler,
		ICMPTimeout: 5 * time.Second,
	}, flow, true).(*gvisorPacketStack)
	// 人为将阈值设为 1，确保任何新建 SYN 都会命中熔断保护并计入 TCPDrops。
	gStack.maxGoroutines = 1
	if err := gStack.Start(); err != nil {
		flow.Close()
		t.Fatal(err)
	}
	defer func() {
		flow.Close()
		_ = gStack.Close()
	}()

	client, err := mipstack.New(mipstack.Config{
		LocalAddresses: []netip.Prefix{netip.MustParsePrefix("198.18.0.1/30")},
		MTU:            DefaultTunnelMTU,
	})
	if err != nil {
		t.Fatal(err)
	}
	if err := client.Start(); err != nil {
		t.Fatal(err)
	}
	defer client.Close()

	go func() {
		buffers := [][]byte{make([]byte, MaxPacketSize)}
		sizes := make([]int, 1)
		for {
			n, err := client.Read(buffers, sizes, 0)
			if n > 0 && sizes[0] > 0 {
				if pushErr := flow.PushInput(buffers[0][:sizes[0]]); pushErr != nil {
					return
				}
			}
			if err != nil {
				return
			}
		}
	}()
	go func() {
		for {
			pkt, err := flow.PullOutput()
			if err != nil {
				return
			}
			_, _ = client.Write([][]byte{pkt}, 0)
		}
	}()

	dialCtx, cancel := context.WithTimeout(t.Context(), time.Second)
	defer cancel()
	conn, err := client.DialTCP(dialCtx, "tcp4", netip.AddrPort{}, netip.MustParseAddrPort("203.0.113.20:443"))
	if err == nil {
		_ = conn.Close()
		t.Fatal("expected DialTCP to be rejected by emergency goroutine breaker")
	}
	if gStack.TCPDrops() == 0 {
		t.Fatal("expected TCPDrops > 0 after emergency breaker triggered")
	}
}

func TestGoroutineSpikeSummaryHandlesOverflowAndReportsRealFrames(t *testing.T) {
	// 启动少量真实等待协程确保采样结果包含有效非 runtime 业务帧。
	stop := make(chan struct{})
	var wg sync.WaitGroup
	for range 8 {
		wg.Add(1)
		go func() {
			defer wg.Done()
			<-stop
		}()
	}
	defer func() {
		close(stop)
		wg.Wait()
	}()

	runtime.Gosched()
	summary := GoroutineSpikeSummary()
	if !strings.Contains(summary, "st=") || !strings.Contains(summary, "top=") {
		t.Fatalf("unexpected summary format: %q", summary)
	}
	if strings.Contains(summary, "top=runtime:") {
		t.Fatalf("did not expect unpopulated runtime fallback in summary: %q", summary)
	}
	if strings.Contains(summary, "samp=512") {
		t.Fatalf("did not expect legacy samp=512 truncation label in summary: %q", summary)
	}
}
