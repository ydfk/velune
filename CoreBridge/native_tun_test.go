//go:build darwin && !ios

package corebridge

import (
	"errors"
	"os"
	"testing"

	"github.com/metacubex/mihomo/constant/features"
)

func TestMacOSNativeTunIncludesGVisor(t *testing.T) {
	if !features.WithGVisor {
		t.Fatal("macOS 原生 TUN 构建必须包含 with_gvisor，以支持 mixed 与 gvisor 协议栈")
	}
}

func TestBuildNativeTunConfigEnablesDarwinNativeDNS(t *testing.T) {
	cfg := buildNativeTunConfig(defaultNativeTunOptions(), false)
	if cfg.DNSMode != "native" {
		t.Fatalf("macOS 原生 TUN 必须显式设置 DNSMode=native 以注册临时会话级 DNS，实际 %q", cfg.DNSMode)
	}
	if !cfg.AutoRoute || !cfg.AutoDetectInterface {
		t.Fatalf("期望启用 AutoRoute 与 AutoDetectInterface，实际 AutoRoute=%v AutoDetectInterface=%v", cfg.AutoRoute, cfg.AutoDetectInterface)
	}
	if len(cfg.Inet4Address) != 1 || cfg.Inet4Address[0].String() != "198.18.0.1/30" {
		t.Fatalf("IPv4 TUN 地址不符合预期: %v", cfg.Inet4Address)
	}
	if len(cfg.Inet6Address) != 0 {
		t.Fatalf("ipv6=false 时不应分配 IPv6 TUN 地址，实际 %v", cfg.Inet6Address)
	}
	hasUDP, hasTCP := false, false
	for _, entry := range cfg.DNSHijack {
		if entry == "any:53" {
			hasUDP = true
		}
		if entry == "tcp://any:53" {
			hasTCP = true
		}
	}
	if !hasUDP || !hasTCP {
		t.Fatalf("DNSHijack 必须包含 any:53 与 tcp://any:53，实际 %v", cfg.DNSHijack)
	}
}

func TestNativeTunOptionsNormalization(t *testing.T) {
	opts, err := ParseNativeTunOptionsForBridge([]byte(`{"stack":"gvisor","mtu":100,"strictRoute":true,"enableMixedPort":true,"mixedPort":7890}`))
	if err != nil {
		t.Fatalf("解析 NativeTunOptions 失败: %v", err)
	}
	if opts.Stack != "gvisor" {
		t.Fatalf("期望 stack=gvisor，实际 %s", opts.Stack)
	}
	if opts.MTU != 9000 {
		t.Fatalf("异常 MTU 应回退为 9000，实际 %d", opts.MTU)
	}
	if opts.MixedPort != 7890 || !opts.EnableMixedPort || !opts.StrictRoute {
		t.Fatalf("其他选项不符合预期: %+v", opts)
	}

	fallback, err := ParseNativeTunOptionsForBridge([]byte(`{"stack":"unknown","mtu":1500,"mixedPort":99999}`))
	if err != nil {
		t.Fatalf("未知 stack 应回退而非报错: %v", err)
	}
	if fallback.Stack != "mixed" || fallback.MTU != 1500 || fallback.MixedPort != 0 {
		t.Fatalf("回退结果不符合预期: %+v", fallback)
	}

	if _, err := ParseNativeTunOptionsForBridge([]byte(`{broken`)); !errors.Is(err, ErrConfiguration) {
		t.Fatalf("损坏 JSON 应返回 ErrConfiguration，实际 %v", err)
	}
}

func TestStartNativeTunRequiresRootAndDoesNotLeakRuntime(t *testing.T) {
	if os.Geteuid() == 0 {
		t.Skip("当前为 root 环境，跳过非 root 拒绝校验")
	}
	minimal := []byte("mode: rule\ndns:\n  enable: true\n  nameserver: [127.0.0.1]\nrules:\n  - MATCH,DIRECT\n")
	dir := t.TempDir()
	_, _, _, err := StartNativeTun(minimal, dir, defaultNativeTunOptions())
	if !errors.Is(err, ErrPermissionDenied) {
		t.Fatalf("非 root 启动原生 TUN 应返回 ErrPermissionDenied，实际 %v", err)
	}

	// 确认失败未污染全局 activeRuntime，随后可正常启动本地混合代理并关闭。
	rt, port, err := StartLocalProxy(minimal, dir)
	if err != nil {
		t.Fatalf("原生 TUN 拒绝后本地代理应仍可启动: %v", err)
	}
	if port <= 0 {
		t.Fatalf("本地代理端口异常: %d", port)
	}
	if err := rt.Stop(); err != nil {
		t.Fatalf("停止本地代理失败: %v", err)
	}
}
