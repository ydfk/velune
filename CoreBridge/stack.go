package corebridge

import (
	"context"
	"net/netip"
	"runtime"
	"sync/atomic"
	"time"

	C "github.com/metacubex/mihomo/constant"
	"github.com/metacubex/mihomo/listener/sing"
	"github.com/metacubex/mihomo/listener/sing_tun"
	"github.com/metacubex/mihomo/log"
	"github.com/metacubex/mihomo/tunnel"
	tun "github.com/metacubex/sing-tun"
)

// packetStackDiagnostics 提供跨协议栈统一的脱敏诊断接口。
type packetStackDiagnostics interface {
	TCPDrops() int64
	StackName() string
}

// NewPacketStack 只装配公开接口；配置加载、系统路由与出口循环防护另行验证。
// 返回对象尚未启动，由所有者串行调用 Start、Close 并关闭 PacketFlow。
func NewPacketStack(flow *PacketFlow) (tun.Stack, error) {
	return newPacketStack(flow, nil, true, nil, nil)
}

func newPacketStack(flow *PacketFlow, session *tunnel.PacketSession, ipv6Enabled bool, dnsDrops, udpDrops *atomic.Int64) (tun.Stack, error) {
	listener, err := sing.NewListenerHandler(sing.ListenerConfig{Tunnel: tunnel.Tunnel, Type: C.TUN})
	if err != nil {
		return nil, err
	}
	inet4Addresses := []netip.Prefix{netip.MustParsePrefix("198.18.0.1/30")}
	var inet6Addresses []netip.Prefix
	// 对齐 Clash Mi 的 any:53 劫持语义，避免 App 直连第三方 53 端口绕过内核 DNS。
	dnsAddrPorts := []netip.AddrPort{
		netip.MustParseAddrPort("198.18.0.2:53"),
		netip.MustParseAddrPort("0.0.0.0:53"),
	}
	if ipv6Enabled {
		inet6Addresses = []netip.Prefix{netip.MustParsePrefix("fdfe:dcba:9877::1/126")}
		dnsAddrPorts = append(dnsAddrPorts, netip.MustParseAddrPort("[::]:53"))
	}
	handler := &sing_tun.ListenerHandler{
		ListenerHandler: listener,
		Inet4Address:    inet4Addresses,
		Inet6Address:    inet6Addresses,
		DnsAddrPorts:    dnsAddrPorts,
	}
	stackContext := context.Background()
	var ownedHandler tun.Handler = handler
	if session != nil {
		stackContext = session.Context()
		lowMemory := runtime.GOOS == "ios"
		dnsSlotLimit := 128
		maxGoroutines := 0
		if lowMemory {
			// iOS 上提高 DNS 并发槽位至 64，减少图文/多域名突发时的 DNS 丢包。
			dnsSlotLimit = 64
			maxGoroutines = iosMaxGoroutinesForNewFlow
		}
		ownedHandler = &packetSessionStackHandler{
			ListenerHandler: handler,
			session:         session,
			dnsSlots:        make(chan struct{}, dnsSlotLimit),
			dnsDrops:        dnsDrops,
			lowMemory:       lowMemory,
			maxGoroutines:   maxGoroutines,
			udpDrops:        udpDrops,
		}
	}
	return newPreferredPacketStack(tun.StackOptions{
		Context:     stackContext,
		Tun:         flow,
		TunOptions:  tun.Options{MTU: DefaultTunnelMTU, Inet4Address: inet4Addresses, Inet6Address: inet6Addresses},
		Handler:     ownedHandler,
		Logger:      log.SingLogger,
		UDPTimeout:  time.Minute,
		ICMPTimeout: 10 * time.Second,
	}, flow), nil
}
