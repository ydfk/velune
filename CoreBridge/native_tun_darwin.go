//go:build darwin && !ios

package corebridge

import (
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"net/netip"
	"os"
	"path/filepath"
	"strings"
	"syscall"

	"github.com/gofrs/uuid/v5"
	C "github.com/metacubex/mihomo/constant"
	"github.com/metacubex/mihomo/hub/executor"
	LC "github.com/metacubex/mihomo/listener/config"
	"github.com/metacubex/mihomo/listener/sing_tun"
	L "github.com/metacubex/mihomo/log"
	"github.com/metacubex/mihomo/tunnel"
	"github.com/metacubex/mihomo/tunnel/statistic"
	singtun "github.com/metacubex/sing-tun"
)

var (
	ErrPermissionDenied     = errors.New("root privileges required for native TUN")
	ErrNativeTunFailed      = errors.New("native TUN failed to start")
	ErrNativeTunUnsupported = errors.New("native TUN is not supported on this platform")
)

// NativeTunOptions 控制 macOS 原生 utun 虚拟网卡与可选本地混合代理监听参数。
type NativeTunOptions struct {
	Stack           string `json:"stack"`
	MTU             int    `json:"mtu"`
	StrictRoute     bool   `json:"strictRoute"`
	EnableMixedPort bool   `json:"enableMixedPort"`
	MixedPort       int    `json:"mixedPort"`
	AllowLAN        bool   `json:"allowLAN"`
}

func defaultNativeTunOptions() NativeTunOptions {
	return NativeTunOptions{
		Stack:           "mixed",
		MTU:             9000,
		StrictRoute:     true,
		EnableMixedPort: true,
		MixedPort:       0,
		AllowLAN:        false,
	}
}

func normalizeNativeTunOptions(opts NativeTunOptions) NativeTunOptions {
	switch strings.ToLower(strings.TrimSpace(opts.Stack)) {
	case "system":
		opts.Stack = "system"
	case "gvisor":
		opts.Stack = "gvisor"
	default:
		opts.Stack = "mixed"
	}
	if opts.MTU < 1280 || opts.MTU > 9000 {
		opts.MTU = 9000
	}
	if opts.MixedPort < 0 || opts.MixedPort > 65535 {
		opts.MixedPort = 0
	}
	return opts
}

func parseNativeTunOptions(raw []byte) (NativeTunOptions, error) {
	opts := defaultNativeTunOptions()
	if len(raw) == 0 {
		return opts, nil
	}
	if err := json.Unmarshal(raw, &opts); err != nil {
		return opts, ErrConfiguration
	}
	return normalizeNativeTunOptions(opts), nil
}

func ParseNativeTunOptionsForBridge(raw []byte) (NativeTunOptions, error) {
	return parseNativeTunOptions(raw)
}

func tunStackFromString(stack string) C.TUNStack {
	switch stack {
	case "system":
		return C.TunSystem
	case "gvisor":
		return C.TunGvisor
	default:
		return C.TunMixed
	}
}

func buildNativeTunConfig(opts NativeTunOptions, ipv6 bool) LC.Tun {
	opts = normalizeNativeTunOptions(opts)
	inet4Addrs := []netip.Prefix{netip.MustParsePrefix("198.18.0.1/30")}
	var inet6Addrs []netip.Prefix
	if ipv6 {
		inet6Addrs = []netip.Prefix{netip.MustParsePrefix("fdfe:dcba:9877::1/126")}
	}
	// 显式启用 DNSModeNative：sing-tun 通过 SCDynamicStoreAddTemporaryValue 注册会话级 catch-all DNS，
	// 关闭或进程退出时自动撤销，不污染网卡持久 DNS 设置，并在启停时自动刷新 dscacheutil 缓存。
	return LC.Tun{
		Enable:                 true,
		Stack:                  tunStackFromString(opts.Stack),
		DNSMode:                singtun.DNSModeNative,
		AutoRoute:              true,
		AutoDetectInterface:    true,
		StrictRoute:            opts.StrictRoute,
		MTU:                    uint32(opts.MTU),
		EndpointIndependentNat: true,
		Inet4Address:           inet4Addrs,
		Inet6Address:           inet6Addrs,
		DNSHijack:              []string{"any:53", "tcp://any:53"},
	}
}

// StartNativeTun 在 macOS 上直接通过 Mihomo 上游 sing_tun 创建 utun 虚拟网卡、配置路由并注册临时会话级 DNS。
// 需由 root 权限（SMAppService.daemon）调用；失败时会完整回滚并清理 activeRuntime。
func StartNativeTun(content []byte, directory string, opts NativeTunOptions) (*Runtime, string, int, error) {
	opts = normalizeNativeTunOptions(opts)

	coreMu.Lock()
	defer coreMu.Unlock()
	if activeRuntime != nil {
		return nil, "", 0, ErrAlreadyRunning
	}
	if !filepath.IsAbs(directory) {
		return nil, "", 0, ErrConfiguration
	}
	if os.Geteuid() != 0 {
		return nil, "", 0, ErrPermissionDenied
	}
	if err := os.MkdirAll(directory, 0700); err != nil {
		return nil, "", 0, errors.New("configuration directory unavailable")
	}

	journal := newLogJournal(uuid.Must(uuid.NewV4()).String())
	journal.append(L.INFO, "runtimeStarting", "none")
	committed := false
	defer func() {
		if !committed {
			journal.stop()
		}
	}()

	packetSession, err := tunnel.BeginPacketSession()
	if err != nil {
		return nil, "", 0, err
	}
	defer func() {
		if !committed {
			packetSession.StopAndWait()
		}
	}()

	cfg, scope, changes, groupOrder, err := prepareConfigurationTraced(content, directory, "", false, true, nil)
	defer func() {
		if !committed {
			packetSession.StopAndWait()
			if cfg != nil {
				closeConfiguration(cfg)
			}
			scope.close()
		}
	}()
	if err != nil {
		return nil, "", 0, err
	}
	if !cfg.DNS.Enable {
		return nil, "", 0, fmt.Errorf("%w: DNS must be enabled in TUN mode", ErrNativeTunFailed)
	}

	applyCoreConfiguration(cfg)

	tunConf := buildNativeTunConfig(opts, cfg.General.IPv6)

	tunListener, err := sing_tun.New(tunConf, tunnel.Tunnel)
	if err != nil {
		tunnel.OnSuspend()
		executor.Shutdown()
		if errors.Is(err, syscall.EPERM) || errors.Is(err, syscall.EACCES) {
			return nil, "", 0, ErrPermissionDenied
		}
		return nil, "", 0, fmt.Errorf("%w: %s", ErrNativeTunFailed, sanitizeTunError(err))
	}

	deviceName := extractTunDeviceName(tunListener.Address())

	var proxy *localProxy
	boundPort := 0
	if opts.EnableMixedPort {
		if p, bindErr := bindLocalProxy(opts.MixedPort, opts.AllowLAN); bindErr == nil {
			proxy = p
			boundPort = p.listener.Addr().(*net.TCPAddr).Port
		} else {
			journal.append(L.WARNING, "runtimeStarting", "mixedPortUnavailable")
		}
	}

	controlContext, controlCancel := contextWithParent(packetSession.Context())
	rt := &Runtime{
		proxy:          proxy,
		nativeTun:      tunListener,
		geo:            scope,
		logs:           journal,
		controlContext: controlContext,
		controlCancel:  controlCancel,
		controlSlots:   make(chan struct{}, 12),
		packetSession:  packetSession,
		configuration:  cfg,
		changes:        append(changes, fmt.Sprintf("tun: native utun (%s, stack=%s, mtu=%d)", deviceName, opts.Stack, opts.MTU)),
		groupOrder:     groupOrder,
	}
	rt.uploadBase, rt.downloadBase = statistic.DefaultManager.Total()
	journal.append(L.INFO, "runtimeReady", "none")
	activeRuntime = rt
	if proxy != nil {
		go proxy.serve()
	}
	committed = true
	return rt, deviceName, boundPort, nil
}

func extractTunDeviceName(address string) string {
	trimmed := strings.TrimSpace(address)
	if trimmed == "" {
		return "utun"
	}
	if idx := strings.IndexByte(trimmed, '('); idx > 0 {
		return trimmed[:idx]
	}
	return trimmed
}

func sanitizeTunError(err error) string {
	if err == nil {
		return "unknown"
	}
	text := strings.ReplaceAll(err.Error(), "\n", " ")
	text = strings.ReplaceAll(text, "\r", " ")
	if len(text) > 160 {
		text = text[:160]
	}
	return text
}
