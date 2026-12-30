//go:build with_gvisor

package corebridge

import (
	"context"
	"errors"
	"net/netip"
	"runtime"
	"sync"
	"sync/atomic"
	"time"

	"github.com/metacubex/gvisor/pkg/buffer"
	"github.com/metacubex/gvisor/pkg/tcpip"
	"github.com/metacubex/gvisor/pkg/tcpip/adapters/gonet"
	"github.com/metacubex/gvisor/pkg/tcpip/header"
	"github.com/metacubex/gvisor/pkg/tcpip/link/channel"
	"github.com/metacubex/gvisor/pkg/tcpip/stack"
	"github.com/metacubex/gvisor/pkg/tcpip/transport/icmp"
	"github.com/metacubex/gvisor/pkg/tcpip/transport/tcp"
	"github.com/metacubex/gvisor/pkg/tcpip/transport/udp"
	"github.com/metacubex/gvisor/pkg/waiter"
	tun "github.com/metacubex/sing-tun"
	"github.com/metacubex/sing/common/logger"
	M "github.com/metacubex/sing/common/metadata"
)

const (
	gvisorIOSMaxInFlightTCP      = 512
	gvisorDesktopMaxInFlightTCP  = 1024
	gvisorIOSChannelQueueSize    = 256
	gvisorIOSTimeWaitTimeout     = 5 * time.Second
	gvisorIOSLingerTimeout       = 5 * time.Second
	gvisorDesktopTimeWaitTimeout = 15 * time.Second
	gvisorDesktopLingerTimeout   = 15 * time.Second
)

// newPreferredPacketStack 在启用 with_gvisor 构建标签时优先使用 gVisor 协议栈，
// 避免 mipstack 每条 TCP 连接独占大栈帧协程与 60 秒 TIME_WAIT 堆积导致 iOS 熔断或 Jetsam。
func newPreferredPacketStack(options tun.StackOptions, flow *PacketFlow) tun.Stack {
	return newGVisorPacketStackWithMode(options, flow, runtime.GOOS == "ios")
}

// gvisorPacketStack 基于 gVisor channel.Endpoint 实现低协程占用的 PacketFlow 协议栈。
// 单条活跃或 TIME_WAIT 的 TCP 连接均不独占协议栈协程，适合 iOS 50 MiB 扩展内存约束。
type gvisorPacketStack struct {
	ctx           context.Context
	loopCtx       context.Context
	loopCancel    context.CancelFunc
	flow          *PacketFlow
	inet4Address  netip.Addr
	inet6Address  netip.Addr
	broadcastAddr netip.Addr
	icmpTimeout   time.Duration
	handler       tun.Handler
	logger        logger.Logger
	lowMemory     bool
	tcpSlots      chan struct{}
	tcpDrops      atomic.Int64
	maxGoroutines int
	endpoint      *channel.Endpoint
	ipStack       *stack.Stack
	wg            sync.WaitGroup
}

func (s *gvisorPacketStack) TCPDrops() int64 {
	return s.tcpDrops.Load()
}

func (s *gvisorPacketStack) StackName() string {
	return "gvisor"
}

func (s *gvisorPacketStack) Handler() tun.Handler {
	return s.handler
}

func newGVisorPacketStackWithMode(options tun.StackOptions, flow *PacketFlow, lowMemory bool) tun.Stack {
	var inet4Address, inet6Address netip.Addr
	if len(options.TunOptions.Inet4Address) > 0 {
		inet4Address = options.TunOptions.Inet4Address[0].Addr()
	}
	if len(options.TunOptions.Inet6Address) > 0 {
		inet6Address = options.TunOptions.Inet6Address[0].Addr()
	}
	baseCtx := options.Context
	if baseCtx == nil {
		baseCtx = context.Background()
	}
	loopCtx, loopCancel := context.WithCancel(baseCtx)
	var tcpSlots chan struct{}
	maxGoroutines := 0
	if lowMemory {
		tcpSlots = make(chan struct{}, gvisorIOSMaxInFlightTCP)
		maxGoroutines = iosMaxGoroutinesForNewFlow
	}
	return &gvisorPacketStack{
		ctx:           baseCtx,
		loopCtx:       loopCtx,
		loopCancel:    loopCancel,
		flow:          flow,
		inet4Address:  inet4Address,
		inet6Address:  inet6Address,
		broadcastAddr: tun.BroadcastAddr(options.TunOptions.Inet4Address),
		icmpTimeout:   options.ICMPTimeout,
		handler:       options.Handler,
		logger:        options.Logger,
		lowMemory:     lowMemory,
		tcpSlots:      tcpSlots,
		maxGoroutines: maxGoroutines,
	}
}

func configureGVisorTCPOptions(ipStack *stack.Stack, lowMemory bool) {
	var recvOpt tcpip.TCPReceiveBufferSizeRangeOption
	var sendOpt tcpip.TCPSendBufferSizeRangeOption
	var twTimeout tcpip.TCPTimeWaitTimeoutOption
	var lingerTimeout tcpip.TCPLingerTimeoutOption
	if lowMemory {
		recvOpt = tcpip.TCPReceiveBufferSizeRangeOption{Min: 4096, Default: 65536, Max: 262144}
		sendOpt = tcpip.TCPSendBufferSizeRangeOption{Min: 4096, Default: 65536, Max: 262144}
		twTimeout = tcpip.TCPTimeWaitTimeoutOption(gvisorIOSTimeWaitTimeout)
		lingerTimeout = tcpip.TCPLingerTimeoutOption(gvisorIOSLingerTimeout)
	} else {
		recvOpt = tcpip.TCPReceiveBufferSizeRangeOption{Min: 4096, Default: 131072, Max: 1048576}
		sendOpt = tcpip.TCPSendBufferSizeRangeOption{Min: 4096, Default: 131072, Max: 1048576}
		twTimeout = tcpip.TCPTimeWaitTimeoutOption(gvisorDesktopTimeWaitTimeout)
		lingerTimeout = tcpip.TCPLingerTimeoutOption(gvisorDesktopLingerTimeout)
	}
	_ = ipStack.SetTransportProtocolOption(tcp.ProtocolNumber, &recvOpt)
	_ = ipStack.SetTransportProtocolOption(tcp.ProtocolNumber, &sendOpt)
	_ = ipStack.SetTransportProtocolOption(tcp.ProtocolNumber, &twTimeout)
	_ = ipStack.SetTransportProtocolOption(tcp.ProtocolNumber, &lingerTimeout)
	twReuse := tcpip.TCPTimeWaitReuseOption(tcpip.TCPTimeWaitReuseGlobal)
	_ = ipStack.SetTransportProtocolOption(tcp.ProtocolNumber, &twReuse)
}

func (s *gvisorPacketStack) Start() error {
	ep := channel.New(gvisorIOSChannelQueueSize, DefaultTunnelMTU, "")
	ipStack, err := tun.NewGVisorStackWithOptions(ep, stack.NICOptions{})
	if err != nil {
		ep.Close()
		return err
	}
	configureGVisorTCPOptions(ipStack, s.lowMemory)

	maxInFlight := gvisorDesktopMaxInFlightTCP
	if s.lowMemory {
		maxInFlight = gvisorIOSMaxInFlightTCP
	}
	tcpForwarder := tcp.NewForwarder(ipStack, 0, maxInFlight, s.forwardTCP)
	ipStack.SetTransportProtocolHandler(tcp.ProtocolNumber, tcpForwarder.HandlePacket)
	ipStack.SetTransportProtocolHandler(udp.ProtocolNumber, tun.NewUDPForwarder(s.ctx, ipStack, s.handler).HandlePacket)
	icmpForwarder := tun.NewICMPForwarder(s.ctx, ipStack, s.inet4Address, s.inet6Address, s.handler, s.icmpTimeout)
	ipStack.SetTransportProtocolHandler(icmp.ProtocolNumber4, icmpForwarder.HandlePacket)
	ipStack.SetTransportProtocolHandler(icmp.ProtocolNumber6, icmpForwarder.HandlePacket)

	s.endpoint = ep
	s.ipStack = ipStack
	s.wg.Add(2)
	go s.readLoop()
	go s.writeLoop()
	return nil
}

func (s *gvisorPacketStack) Close() error {
	s.loopCancel()
	if s.endpoint != nil {
		s.endpoint.Attach(nil)
		s.endpoint.Close()
	}
	if s.ipStack != nil {
		s.ipStack.Close()
		for _, endpoint := range s.ipStack.CleanupEndpoints() {
			endpoint.Abort()
		}
	}
	// 等待读写循环退出，前提是调用方已先关闭 PacketFlow 以唤醒 Read。
	s.wg.Wait()
	return nil
}

func (s *gvisorPacketStack) readLoop() {
	defer s.wg.Done()
	scratch := make([]byte, MaxPacketSize)
	for {
		n, err := s.flow.Read(scratch)
		if n > 0 {
			s.processInboundPacket(scratch[:n])
		}
		if err != nil {
			if errors.Is(err, context.Canceled) || isClosedError(err) {
				return
			}
			if s.logger != nil {
				s.logger.Error(err)
			}
		}
	}
}

func (s *gvisorPacketStack) processInboundPacket(ipPacket []byte) {
	if len(ipPacket) < 1 {
		return
	}
	version := ipPacket[0] >> 4
	// 未启用 IPv6 时直接丢弃 IPv6 包，避免误送入协议栈。
	if !s.inet6Address.IsValid() && version == 6 {
		return
	}
	destination, ok := packetDestination(ipPacket)
	if !ok {
		return
	}
	if destination == s.broadcastAddr || !destination.IsGlobalUnicast() {
		_, _ = s.flow.Write(ipPacket)
		return
	}
	var proto tcpip.NetworkProtocolNumber
	switch version {
	case 4:
		proto = header.IPv4ProtocolNumber
	case 6:
		proto = header.IPv6ProtocolNumber
	default:
		return
	}
	pkt := stack.NewPacketBuffer(stack.PacketBufferOptions{
		Payload: buffer.MakeWithData(ipPacket),
	})
	s.endpoint.InjectInbound(proto, pkt)
	pkt.DecRef()
}

func (s *gvisorPacketStack) writeLoop() {
	defer s.wg.Done()
	scratch := make([]byte, MaxPacketSize)
	for {
		pkt := s.endpoint.ReadContext(s.loopCtx)
		if pkt == nil {
			return
		}
		offset := 0
		for _, slice := range pkt.AsSlices() {
			if offset+len(slice) > len(scratch) {
				offset = 0
				break
			}
			offset += copy(scratch[offset:], slice)
		}
		pkt.DecRef()
		if offset == 0 {
			continue
		}
		if _, err := s.flow.Write(scratch[:offset]); isClosedError(err) {
			return
		}
	}
}

func (s *gvisorPacketStack) forwardTCP(r *tcp.ForwarderRequest) {
	// 极端协程风暴下触发应急熔断，避免突破 iOS 50 MiB 扩展内存上限。
	if s.maxGoroutines > 0 && runtime.NumGoroutine() >= s.maxGoroutines {
		s.tcpDrops.Add(1)
		r.Complete(true)
		return
	}
	if s.tcpSlots != nil {
		select {
		case s.tcpSlots <- struct{}{}:
		default:
			s.tcpDrops.Add(1)
			r.Complete(true)
			return
		}
	}
	releaseSlot := func() {
		if s.tcpSlots != nil {
			<-s.tcpSlots
		}
	}

	var wq waiter.Queue
	endpoint, err := r.CreateEndpoint(&wq)
	if err != nil {
		r.Complete(true)
		releaseSlot()
		return
	}
	r.Complete(false)

	endpoint.SocketOptions().SetKeepAlive(true)
	keepAliveIdle := tcpip.KeepaliveIdleOption(30 * time.Second)
	_ = endpoint.SetSockOpt(&keepAliveIdle)
	keepAliveInterval := tcpip.KeepaliveIntervalOption(15 * time.Second)
	_ = endpoint.SetSockOpt(&keepAliveInterval)
	_ = endpoint.SetSockOptInt(tcpip.KeepaliveCountOption, 4)

	tcpConn := gonet.NewTCPConn(&wq, endpoint)
	// gVisor 被动接管连接中 RemoteAddr 为客户端源地址，LocalAddr 为目标地址。
	lAddr := tcpConn.RemoteAddr()
	rAddr := tcpConn.LocalAddr()
	if lAddr == nil || rAddr == nil {
		_ = tcpConn.Close()
		releaseSlot()
		return
	}

	metadata := M.Metadata{
		Source:      M.SocksaddrFromNet(lAddr),
		Destination: M.SocksaddrFromNet(rAddr),
	}
	go func() {
		defer releaseSlot()
		if err := s.handler.NewConnection(s.ctx, tcpConn, metadata); err != nil {
			endpoint.Abort()
		}
	}()
}
