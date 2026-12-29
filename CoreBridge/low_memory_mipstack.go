package corebridge

import (
	"context"
	"errors"
	"net/netip"
	"runtime"
	"sync"
	"sync/atomic"
	"time"

	"github.com/metacubex/mipstack"
	tun "github.com/metacubex/sing-tun"
	"github.com/metacubex/sing/common/buf"
	E "github.com/metacubex/sing/common/exceptions"
	"github.com/metacubex/sing/common/logger"
	M "github.com/metacubex/sing/common/metadata"
	N "github.com/metacubex/sing/common/network"
)

// packetStackConfig 为 PacketFlow 专用协议栈生成按平台裁剪的 mipstack 配置。
// iOS NEPacketTunnelProvider 只有 50 MiB 硬内存限制，而 mipstack 默认 TCP 单连接自动扩窗可达 16 MiB、
// UDP 默认接收缓冲 4 MiB；在此显式收敛缓冲上限与最大连接数，彻底消除后台长连接击穿 Jetsam 的风险。
func packetStackConfig(lowMemory bool) mipstack.Config {
	if lowMemory {
		return mipstack.Config{
			Promiscuous:       true,
			MTU:               DefaultTunnelMTU,
			MaxTCPConnections: 1024,
			TCP: mipstack.TCPSocketDefaults{
				ReceiveBuffer:        16 * 1024,
				MaximumReceiveBuffer: 64 * 1024,
				SendBuffer:           16 * 1024,
				MaximumSendBuffer:    64 * 1024,
				AcceptQueue:          64,
				SYNBacklog:           128,
				KeepAlive:            true,
				KeepAliveConfig: mipstack.KeepAliveConfig{
					Idle:     30 * time.Second,
					Interval: 15 * time.Second,
					Count:    4,
				},
				IdleTimeout: 10 * time.Minute,
				UserTimeout: 45 * time.Second,
			},
			UDP: mipstack.UDPSocketDefaults{
				DatagramSocketDefaults: mipstack.DatagramSocketDefaults{
					ReceiveBuffer: 64 * 1024,
				},
			},
		}
	}
	return mipstack.Config{
		Promiscuous: true,
		MTU:         DefaultTunnelMTU,
		TCP: mipstack.TCPSocketDefaults{
			ReceiveBuffer:        128 * 1024,
			MaximumReceiveBuffer: 1024 * 1024,
			SendBuffer:           128 * 1024,
			MaximumSendBuffer:    1024 * 1024,
			KeepAlive:            true,
			KeepAliveConfig: mipstack.KeepAliveConfig{
				Idle:     30 * time.Second,
				Interval: 15 * time.Second,
				Count:    4,
			},
			IdleTimeout: 10 * time.Minute,
		},
		UDP: mipstack.UDPSocketDefaults{
			DatagramSocketDefaults: mipstack.DatagramSocketDefaults{
				ReceiveBuffer: 256 * 1024,
			},
		},
	}
}

const iosMaxGoroutinesForNewFlow = 1500

// lowMemoryMipstack 直接基于 mipstack 公开 API 实现 tun.Stack，不修改 sing-tun 或 mipstack 上游。
type lowMemoryMipstack struct {
	ctx           context.Context
	flow          *PacketFlow
	inet4Address  netip.Addr
	inet6Address  netip.Addr
	broadcastAddr netip.Addr
	icmpMapping   *tun.DirectRouteMapping
	icmpSlots     chan struct{}
	tcpSlots      chan struct{}
	tcpDrops      atomic.Int64
	maxGoroutines int
	handler       tun.Handler
	logger        logger.Logger
	lowMemory     bool
	stack         *mipstack.Stack
	wg            sync.WaitGroup
}

func (s *lowMemoryMipstack) TCPDrops() int64 {
	return s.tcpDrops.Load()
}

func (s *lowMemoryMipstack) StackName() string {
	return "mipstack"
}

func (s *lowMemoryMipstack) Handler() tun.Handler {
	return s.handler
}

func newLowMemoryMipstack(options tun.StackOptions, flow *PacketFlow) tun.Stack {
	return newLowMemoryMipstackWithMode(options, flow, runtime.GOOS == "ios")
}

func newLowMemoryMipstackWithMode(options tun.StackOptions, flow *PacketFlow, lowMemory bool) tun.Stack {
	var inet4Address, inet6Address netip.Addr
	if len(options.TunOptions.Inet4Address) > 0 {
		inet4Address = options.TunOptions.Inet4Address[0].Addr()
	}
	if len(options.TunOptions.Inet6Address) > 0 {
		inet6Address = options.TunOptions.Inet6Address[0].Addr()
	}
	var tcpSlots chan struct{}
	maxGoroutines := 0
	if lowMemory {
		tcpSlots = make(chan struct{}, 512)
		maxGoroutines = iosMaxGoroutinesForNewFlow
	}
	return &lowMemoryMipstack{
		ctx:           options.Context,
		flow:          flow,
		inet4Address:  inet4Address,
		inet6Address:  inet6Address,
		broadcastAddr: tun.BroadcastAddr(options.TunOptions.Inet4Address),
		icmpMapping:   tun.NewDirectRouteMapping(options.ICMPTimeout),
		icmpSlots:     make(chan struct{}, 16),
		tcpSlots:      tcpSlots,
		maxGoroutines: maxGoroutines,
		handler:       options.Handler,
		logger:        options.Logger,
		lowMemory:     lowMemory,
	}
}

func (s *lowMemoryMipstack) Start() error {
	stack, err := mipstack.New(packetStackConfig(s.lowMemory))
	if err != nil {
		return err
	}
	defer func() {
		if s.stack == nil {
			_ = stack.Close()
		}
	}()
	if _, err = mipstack.NewTCPForwarder(stack, mipstack.TCPForwarderOptions{}, s.forwardTCP); err != nil {
		return err
	}
	if _, err = mipstack.NewUDPForwarder(stack, mipstack.UDPForwarderOptions{}, s.forwardUDP); err != nil {
		return err
	}
	if _, err = mipstack.NewICMPForwarder(stack, mipstack.ICMPForwarderOptions{}, s.forwardICMP); err != nil {
		return err
	}
	if _, err = mipstack.NewIPForwarder(stack, mipstack.IPForwarderOptions{}, func(request *mipstack.IPForwarderRequest) {
		_ = request.Reject()
	}); err != nil {
		return err
	}
	if err = stack.Start(); err != nil {
		return err
	}
	s.stack = stack
	s.wg.Add(2)
	go s.readLoop()
	go s.writeLoop()
	return nil
}

func (s *lowMemoryMipstack) Close() error {
	var err error
	if s.stack != nil {
		err = s.stack.Close()
	}
	// 关闭协议栈后等待读写协程退出，前提是调用方已先关闭 PacketFlow 唤醒 Read。
	s.wg.Wait()
	return err
}

func (s *lowMemoryMipstack) readLoop() {
	defer s.wg.Done()
	buffer := make([]byte, MaxPacketSize)
	packets := make([][]byte, 1)
	for {
		n, err := s.flow.Read(buffer)
		if n > 0 {
			packets[0] = buffer[:n]
			s.processPacket(packets)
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

func (s *lowMemoryMipstack) processPacket(packets [][]byte) {
	ipPacket := packets[0]
	// 当未启用 IPv6（inet6Address 无效）时直接丢弃 IPv6 包，避免误送入协议栈触发无路由异常或回写风暴。
	if !s.inet6Address.IsValid() && len(ipPacket) >= 1 && (ipPacket[0]>>4) == 6 {
		return
	}
	destination, ok := packetDestination(ipPacket)
	if !ok {
		return
	}
	if destination == s.broadcastAddr || !destination.IsGlobalUnicast() {
		if _, err := mipstack.ParseIPPacket(ipPacket); err != nil {
			return
		}
		_, _ = s.flow.Write(ipPacket)
		return
	}
	_, _ = s.stack.Write(packets, 0)
}

func (s *lowMemoryMipstack) writeLoop() {
	defer s.wg.Done()
	batchSize := s.stack.BatchSize()
	if batchSize < 1 {
		batchSize = 1
	}
	if s.lowMemory && batchSize > 32 {
		batchSize = 32
	}
	buffers := make([][]byte, batchSize)
	for i := range buffers {
		buffers[i] = make([]byte, MaxPacketSize)
	}
	sizes := make([]int, batchSize)
	for {
		n, err := s.stack.Read(buffers, sizes, 0)
		for i := range n {
			if sizes[i] > 0 {
				if _, writeErr := s.flow.Write(buffers[i][:sizes[i]]); isClosedError(writeErr) {
					return
				}
			}
		}
		if err != nil {
			if !isClosedError(err) && s.logger != nil {
				s.logger.Error(err)
			}
			return
		}
	}
}

func (s *lowMemoryMipstack) forwardTCP(request *mipstack.TCPForwarderRequest) {
	// iOS 协程数触及硬熔断阈值时直接 Drop SYN，避免风暴期间突破 50 MiB Jetsam 上限。
	if s.maxGoroutines > 0 && runtime.NumGoroutine() >= s.maxGoroutines {
		s.tcpDrops.Add(1)
		_ = request.Drop()
		return
	}
	// iOS 突发连接洪峰时先占槽位做温和反压：使用 Drop 让系统协议栈稍后重传 SYN，避免直接 RST。
	if s.tcpSlots != nil {
		select {
		case s.tcpSlots <- struct{}{}:
		default:
			s.tcpDrops.Add(1)
			_ = request.Drop()
			return
		}
	}
	flow := request.Flow()
	conn, err := request.Accept(s.ctx)
	if err != nil {
		if s.tcpSlots != nil {
			<-s.tcpSlots
		}
		return
	}
	metadata := M.Metadata{
		Source:      M.SocksaddrFromNetIP(flow.Source),
		Destination: M.SocksaddrFromNetIP(flow.Destination),
	}
	go func() {
		defer func() {
			if s.tcpSlots != nil {
				<-s.tcpSlots
			}
		}()
		if err := s.handler.NewConnection(s.ctx, conn, metadata); err != nil {
			_ = conn.SetLinger(0)
			_ = conn.Close()
		}
	}()
}

func (s *lowMemoryMipstack) forwardUDP(request *mipstack.UDPForwarderRequest) {
	flow := request.Flow()
	payload := request.Payload()
	buffer := buf.NewSize(len(payload))
	_, _ = buffer.Write(payload)
	responder, err := request.DetachForReplies()
	if err != nil {
		buffer.Release()
		return
	}
	s.handler.NewPacket(
		s.ctx,
		flow.Source,
		buffer,
		M.Metadata{
			Source:      M.SocksaddrFromNetIP(flow.Source),
			Destination: M.SocksaddrFromNetIP(flow.Destination),
		},
		func(N.PacketConn) N.PacketWriter {
			return &lowMemoryUDPWriter{responder: responder}
		},
	)
}

type lowMemoryUDPWriter struct {
	responder *mipstack.UDPForwarderResponder
}

func (w *lowMemoryUDPWriter) WritePacket(buffer *buf.Buffer, destination M.Socksaddr) error {
	defer buffer.Release()
	if !destination.IsIP() {
		return errors.New("invalid UDP destination")
	}
	_, err := w.responder.ReplyFrom(buffer.Bytes(), destination.AddrPort())
	return err
}

func (s *lowMemoryMipstack) forwardICMP(request *mipstack.ICMPForwarderRequest) {
	message := request.Message()
	if !message.IsEchoRequest() {
		_ = request.Drop()
		return
	}
	if message.Destination == s.inet4Address || message.Destination == s.inet6Address {
		_ = request.ReplyEcho()
		_ = request.Drop()
		return
	}
	select {
	case s.icmpSlots <- struct{}{}:
	default:
		_ = request.Drop()
		return
	}
	responder, err := request.Detach()
	if err != nil {
		<-s.icmpSlots
		return
	}
	go func() {
		defer func() { <-s.icmpSlots }()
		s.forwardDetachedICMP(responder)
	}()
}

func (s *lowMemoryMipstack) forwardDetachedICMP(responder *mipstack.ICMPForwarderResponder) {
	message := responder.Message()
	writer := &lowMemoryICMPWriter{responder: responder}
	action, err := s.icmpMapping.Lookup(tun.DirectRouteSession{Source: message.Source, Destination: message.Destination}, func(timeout time.Duration) (tun.DirectRouteDestination, error) {
		destination, err := s.handler.PrepareConnection(
			N.NetworkICMP,
			M.SocksaddrFrom(message.Source, 0),
			M.SocksaddrFrom(message.Destination, 0),
			writer,
			timeout,
		)
		if err != nil {
			if destination != nil {
				_ = destination.Close()
			}
			return nil, err
		}
		return destination, nil
	})
	if errors.Is(err, tun.ErrReset) {
		_ = responder.Reject()
		return
	} else if errors.Is(err, tun.ErrDrop) {
		_ = responder.Drop()
		return
	}
	if action != nil {
		packet := responder.IPPacket()
		buffer := buf.NewSize(len(packet))
		_, _ = buffer.Write(packet)
		_ = action.WritePacket(buffer)
		return
	}
	_ = responder.ReplyEcho()
	_ = responder.Drop()
}

type lowMemoryICMPWriter struct {
	responder *mipstack.ICMPForwarderResponder
}

func (w *lowMemoryICMPWriter) WritePacket(packet []byte) error {
	return w.responder.ReplyIPPacket(packet)
}

func packetDestination(packet []byte) (netip.Addr, bool) {
	if len(packet) < 1 {
		return netip.Addr{}, false
	}
	switch packet[0] >> 4 {
	case 4:
		if len(packet) < 20 {
			return netip.Addr{}, false
		}
		return netip.AddrFrom4([4]byte(packet[16:20])), true
	case 6:
		if len(packet) < 40 {
			return netip.Addr{}, false
		}
		return netip.AddrFrom16([16]byte(packet[24:40])), true
	default:
		return netip.Addr{}, false
	}
}

func isClosedError(err error) bool {
	if err == nil {
		return false
	}
	return errors.Is(err, context.Canceled) || E.IsClosed(err)
}
