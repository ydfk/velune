package corebridge

import (
	"context"
	"encoding/binary"
	"errors"
	"net/netip"
	"os"
	"testing"
	"time"

	tun "github.com/metacubex/sing-tun"
)

func makeIPv4Packet(totalLength int, dstIP [4]byte) []byte {
	pkt := make([]byte, totalLength)
	pkt[0] = 0x45
	binary.BigEndian.PutUint16(pkt[2:4], uint16(totalLength))
	pkt[8] = 64
	pkt[9] = 6
	pkt[12], pkt[13], pkt[14], pkt[15] = 198, 18, 0, 1
	copy(pkt[16:20], dstIP[:])
	return pkt
}

func TestLowMemoryStackConfigLimitsBuffersAndMTU(t *testing.T) {
	iosCfg := packetStackConfig(true)
	if iosCfg.MTU != DefaultTunnelMTU {
		t.Fatalf("unexpected iOS MTU: %d", iosCfg.MTU)
	}
	if iosCfg.MaxTCPConnections != 512 {
		t.Fatalf("unexpected iOS MaxTCPConnections: %d", iosCfg.MaxTCPConnections)
	}
	if iosCfg.TCP.ReceiveBuffer != 32*1024 || iosCfg.TCP.MaximumReceiveBuffer != 128*1024 {
		t.Fatalf("unexpected iOS TCP receive buffers: %d / %d", iosCfg.TCP.ReceiveBuffer, iosCfg.TCP.MaximumReceiveBuffer)
	}
	if iosCfg.TCP.SendBuffer != 32*1024 || iosCfg.TCP.MaximumSendBuffer != 128*1024 {
		t.Fatalf("unexpected iOS TCP send buffers: %d / %d", iosCfg.TCP.SendBuffer, iosCfg.TCP.MaximumSendBuffer)
	}
	if iosCfg.UDP.ReceiveBuffer != 64*1024 {
		t.Fatalf("unexpected iOS UDP receive buffer: %d", iosCfg.UDP.ReceiveBuffer)
	}
	if iosCfg.TCP.IdleTimeout <= 0 || iosCfg.TCP.UserTimeout <= 0 {
		t.Fatalf("expected positive TCP timeouts on iOS, got idle=%v user=%v", iosCfg.TCP.IdleTimeout, iosCfg.TCP.UserTimeout)
	}

	macCfg := packetStackConfig(false)
	if macCfg.MTU != DefaultTunnelMTU {
		t.Fatalf("unexpected macOS MTU: %d", macCfg.MTU)
	}
	if macCfg.TCP.MaximumReceiveBuffer != 1024*1024 || macCfg.UDP.ReceiveBuffer != 256*1024 {
		t.Fatalf("unexpected macOS buffers: tcp=%d udp=%d", macCfg.TCP.MaximumReceiveBuffer, macCfg.UDP.ReceiveBuffer)
	}
}

func TestLowMemoryMipstackLifecycleAndPacketInjection(t *testing.T) {
	flow, err := NewPacketFlow(16)
	if err != nil {
		t.Fatal(err)
	}
	stack := newLowMemoryMipstackWithMode(tun.StackOptions{
		Context: context.Background(),
		Tun:     flow,
		TunOptions: tun.Options{
			MTU:          DefaultTunnelMTU,
			Inet4Address: []netip.Prefix{netip.MustParsePrefix("198.18.0.1/30")},
			Inet6Address: []netip.Prefix{netip.MustParsePrefix("fdfe:dcba:9877::1/126")},
		},
		ICMPTimeout: 5 * time.Second,
	}, flow, true)
	if err := stack.Start(); err != nil {
		flow.Close()
		t.Fatal(err)
	}
	if err := flow.PushInput(makeIPv4Packet(40, [4]byte{192, 0, 2, 1})); err != nil {
		flow.Close()
		_ = stack.Close()
		t.Fatal(err)
	}
	flow.Close()
	if err := stack.Close(); err != nil {
		t.Fatal(err)
	}
}

func TestPacketFlowPullBatchAndWriteDropOnFull(t *testing.T) {
	flow, err := NewPacketFlow(3)
	if err != nil {
		t.Fatal(err)
	}
	defer flow.Close()

	p1 := makeIPv4Packet(24, [4]byte{1, 1, 1, 1})
	p2 := makeIPv4Packet(32, [4]byte{8, 8, 8, 8})
	p3 := makeIPv4Packet(40, [4]byte{9, 9, 9, 9})
	p4 := makeIPv4Packet(48, [4]byte{4, 4, 4, 4})

	for _, pkt := range [][]byte{p1, p2, p3, p4} {
		n, writeErr := flow.Write(pkt)
		if writeErr != nil || n != len(pkt) {
			t.Fatalf("Write should drop silently when full, got n=%d err=%v", n, writeErr)
		}
	}

	// dst 设为 MaxPacketSize+50（1550 字节）：装入 24+32=56 字节后剩余 1494 < MaxPacketSize，不得取出第 3 包以免丢包。
	dst := make([]byte, MaxPacketSize+50)
	lengths := make([]int32, 4)
	count, err := flow.PullBatch(context.Background(), dst, lengths, 4)
	if err != nil {
		t.Fatal(err)
	}
	if count != 2 || lengths[0] != 24 || lengths[1] != 32 {
		t.Fatalf("unexpected batch result: count=%d lengths=%v", count, lengths)
	}

	// 剩余的第 3 个包仍应完整读出。
	count, err = flow.PullBatch(context.Background(), dst, lengths, 4)
	if err != nil {
		t.Fatal(err)
	}
	if count != 1 || lengths[0] != 40 {
		t.Fatalf("expected remaining third packet, got count=%d lengths=%v", count, lengths)
	}

	// 空队列超时应返回 context.DeadlineExceeded。
	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Millisecond)
	defer cancel()
	if _, err := flow.PullBatch(ctx, dst, lengths, 4); !errors.Is(err, context.DeadlineExceeded) {
		t.Fatalf("expected DeadlineExceeded, got %v", err)
	}

	// 关闭应立即唤醒阻塞的 PullBatch。
	errCh := make(chan error, 1)
	go func() {
		_, err := flow.PullBatch(context.Background(), dst, lengths, 4)
		errCh <- err
	}()
	time.Sleep(10 * time.Millisecond)
	_ = flow.Close()
	select {
	case err := <-errCh:
		if !errors.Is(err, os.ErrClosed) {
			t.Fatalf("expected os.ErrClosed, got %v", err)
		}
	case <-time.After(time.Second):
		t.Fatal("PullBatch remained blocked after Close")
	}
}

func TestTrimMemoryAndSameInterfaceRefreshSafe(t *testing.T) {
	TrimMemory(false)
	TrimMemory(true)
	ReleaseIdleMemory()

	// 未激活运行时调用 UpdateOutboundInterface 不应崩溃。
	r := &Runtime{outboundName: "en0"}
	r.UpdateOutboundInterface("en0")
	r.UpdateOutboundInterface("")
}
