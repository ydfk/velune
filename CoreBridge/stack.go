package corebridge

import (
	"context"
	"net/netip"
	"time"

	C "github.com/metacubex/mihomo/constant"
	"github.com/metacubex/mihomo/listener/sing"
	"github.com/metacubex/mihomo/listener/sing_tun"
	"github.com/metacubex/mihomo/log"
	"github.com/metacubex/mihomo/tunnel"
	tun "github.com/metacubex/sing-tun"
)

// NewPacketStack 只装配公开接口；配置加载、系统路由与出口循环防护另行验证。
// 返回对象尚未启动，由所有者串行调用 Start、Close 并关闭 PacketFlow。
func NewPacketStack(flow *PacketFlow) (tun.Stack, error) { return newPacketStack(flow, nil) }

func newPacketStack(flow *PacketFlow, session *tunnel.PacketSession) (tun.Stack, error) {
	listener, err := sing.NewListenerHandler(sing.ListenerConfig{Tunnel: tunnel.Tunnel, Type: C.TUN})
	if err != nil {
		return nil, err
	}
	addresses := []netip.Prefix{netip.MustParsePrefix("198.18.0.1/30")}
	handler := &sing_tun.ListenerHandler{
		ListenerHandler: listener,
		Inet4Address:    addresses,
		Inet6Address:    []netip.Prefix{netip.MustParsePrefix("fdfe:dcba:9877::1/126")},
		DnsAddrPorts:    []netip.AddrPort{netip.MustParseAddrPort("198.18.0.2:53")},
	}
	stackContext := context.Background()
	var ownedHandler tun.Handler = handler
	if session != nil {
		stackContext = session.Context()
		ownedHandler = &packetSessionStackHandler{ListenerHandler: handler, session: session, dnsSlots: make(chan struct{}, 64)}
	}
	return newLowMemoryMipstack(tun.StackOptions{
		Context:     stackContext,
		Tun:         flow,
		TunOptions:  tun.Options{MTU: DefaultTunnelMTU, Inet4Address: addresses, Inet6Address: []netip.Prefix{netip.MustParsePrefix("fdfe:dcba:9877::1/126")}},
		Handler:     ownedHandler,
		Logger:      log.SingLogger,
		UDPTimeout:  time.Minute,
		ICMPTimeout: 10 * time.Second,
	}, flow), nil
}
