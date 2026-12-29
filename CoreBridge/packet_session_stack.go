package corebridge

import (
	"context"
	"net"
	"net/netip"
	goruntime "runtime"
	"sync/atomic"
	"time"

	"github.com/metacubex/mihomo/component/resolver"
	"github.com/metacubex/mihomo/listener/sing_tun"
	"github.com/metacubex/mihomo/tunnel"
	tun "github.com/metacubex/sing-tun"
	"github.com/metacubex/sing/common/buf"
	M "github.com/metacubex/sing/common/metadata"
	N "github.com/metacubex/sing/common/network"
)

type packetSessionStackHandler struct {
	*sing_tun.ListenerHandler
	session       *tunnel.PacketSession
	dnsSlots      chan struct{}
	dnsDrops      *atomic.Int64
	lowMemory     bool
	maxGoroutines int
	udpDrops      *atomic.Int64
}

func (h *packetSessionStackHandler) PrepareConnection(network string, source, destination M.Socksaddr, route tun.DirectRouteContext, timeout time.Duration) (tun.DirectRouteDestination, error) {
	_, done, accepted := h.session.Acquire()
	if !accepted {
		return nil, tun.ErrDrop
	}
	defer done()
	return h.ListenerHandler.PrepareConnection(network, source, destination, route, timeout)
}
func (h *packetSessionStackHandler) NewConnection(_ context.Context, conn net.Conn, metadata M.Metadata) error {
	ctx, done, accepted := h.session.Acquire()
	if !accepted {
		_ = conn.Close()
		return net.ErrClosed
	}
	defer done()
	stop := context.AfterFunc(ctx, func() { _ = conn.Close() })
	defer stop()
	return h.ListenerHandler.NewConnection(ctx, conn, metadata)
}
func (h *packetSessionStackHandler) NewPacket(_ context.Context, key netip.AddrPort, buffer *buf.Buffer, metadata M.Metadata, initialize func(N.PacketConn) N.PacketWriter) {
	ctx, done, accepted := h.session.Acquire()
	if !accepted {
		buffer.Release()
		return
	}
	if !h.ShouldHijackDns(metadata.Destination.AddrPort()) {
		if h.lowMemory && h.maxGoroutines > 0 && goruntime.NumGoroutine() >= h.maxGoroutines {
			if h.udpDrops != nil {
				h.udpDrops.Add(1)
			}
			buffer.Release()
			done()
			return
		}
		defer done()
		h.ListenerHandler.NewPacket(ctx, key, buffer, metadata, initialize)
		return
	}
	// DNS 接力也属于原会话；有界并发，退出前释放输入和写回所有权。
	select {
	case h.dnsSlots <- struct{}{}:
	default:
		if h.dnsDrops != nil {
			h.dnsDrops.Add(1)
		}
		buffer.Release()
		done()
		return
	}
	writer := initialize(nil)
	go func() {
		defer done()
		defer func() { <-h.dnsSlots }()
		defer buffer.Release()
		if writer == nil || ctx.Err() != nil {
			return
		}
		relayContext, cancel := context.WithTimeout(ctx, resolver.DefaultDnsRelayTimeout)
		defer cancel()
		response, err := resolver.RelayDnsPacket(relayContext, buffer.Bytes(), make([]byte, resolver.SafeDnsPacketSize))
		if err != nil || relayContext.Err() != nil {
			return
		}
		output := buf.As(response)
		if writer.WritePacket(output, metadata.Destination) != nil {
			output.Release()
		}
	}()
}

func (h *packetSessionStackHandler) NewError(_ context.Context, err error) {
	ctx, done, accepted := h.session.Acquire()
	if !accepted {
		return
	}
	defer done()
	h.ListenerHandler.NewError(ctx, err)
}
