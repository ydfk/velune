package corebridge

import (
	"context"
	"encoding/binary"
	"errors"
	"net/netip"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/metacubex/mihomo/component/dialer"
	"github.com/metacubex/mihomo/component/geodata"
	"github.com/metacubex/mihomo/config"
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
	if iosCfg.MaxTCPConnections != 1024 {
		t.Fatalf("unexpected iOS MaxTCPConnections: %d", iosCfg.MaxTCPConnections)
	}
	if iosCfg.TCP.ReceiveBuffer != 16*1024 || iosCfg.TCP.MaximumReceiveBuffer != 64*1024 {
		t.Fatalf("unexpected iOS TCP receive buffers: %d / %d", iosCfg.TCP.ReceiveBuffer, iosCfg.TCP.MaximumReceiveBuffer)
	}
	if iosCfg.TCP.SendBuffer != 16*1024 || iosCfg.TCP.MaximumSendBuffer != 64*1024 {
		t.Fatalf("unexpected iOS TCP send buffers: %d / %d", iosCfg.TCP.SendBuffer, iosCfg.TCP.MaximumSendBuffer)
	}
	if iosCfg.TCP.AcceptQueue != 64 || iosCfg.TCP.SYNBacklog != 128 {
		t.Fatalf("unexpected iOS TCP backlog: accept=%d syn=%d", iosCfg.TCP.AcceptQueue, iosCfg.TCP.SYNBacklog)
	}
	if iosCfg.UDP.ReceiveBuffer != 64*1024 {
		t.Fatalf("unexpected iOS UDP receive buffer: %d", iosCfg.UDP.ReceiveBuffer)
	}
	if iosCfg.TCP.IdleTimeout != 10*time.Minute || iosCfg.TCP.UserTimeout != 45*time.Second {
		t.Fatalf("expected tightened TCP timeouts on iOS, got idle=%v user=%v", iosCfg.TCP.IdleTimeout, iosCfg.TCP.UserTimeout)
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

	stats := ReadRuntimeMemoryStats(r)
	if stats.Goroutines < 1 {
		t.Fatalf("expected at least 1 goroutine, got %d", stats.Goroutines)
	}
	if stats.ActiveConnections < 0 {
		t.Fatalf("unexpected negative active connections: %d", stats.ActiveConnections)
	}
}

func TestTuneHealthChecksForLowMemory(t *testing.T) {
	raw := &config.RawConfig{
		ProxyGroup: []map[string]any{
			{
				"name":     "ManualSelect",
				"type":     "select",
				"url":      "https://example.invalid/generate_204",
				"interval": 300,
			},
			{
				"name":     "AutoTest",
				"type":     "url-test",
				"url":      "https://example.invalid/generate_204",
				"interval": 120,
				"lazy":     false,
			},
			{
				"name":     "FallbackGroup",
				"type":     "fallback",
				"url":      "https://example.invalid/generate_204",
				"interval": 0,
				"lazy":     false,
			},
			{
				"name":     "LoadBalanceGroup",
				"type":     "load-balance",
				"url":      "https://example.invalid/generate_204",
				"interval": 900,
				"lazy":     false,
			},
		},
		ProxyProvider: map[string]map[string]any{
			"ProviderB": {
				"type": "inline",
				"health-check": map[string]any{
					"enable":   true,
					"interval": 180,
					"lazy":     false,
				},
			},
			"ProviderA": {
				"type": "inline",
				"health-check": map[string]any{
					"enable":   true,
					"interval": 300,
					"lazy":     false,
				},
			},
			"ProviderDisabled": {
				"type": "inline",
				"health-check": map[string]any{
					"enable":   false,
					"interval": 60,
					"lazy":     false,
				},
			},
		},
	}

	tuneHealthChecksForLowMemory(raw)

	// 手动选择组应移除周期检查但保留 url。
	selectGroup := raw.ProxyGroup[0]
	if _, hasInterval := selectGroup["interval"]; hasInterval {
		t.Fatalf("expected select group interval to be removed, got %v", selectGroup["interval"])
	}
	if selectGroup["url"] != "https://example.invalid/generate_204" {
		t.Fatalf("expected select group url to be preserved, got %v", selectGroup["url"])
	}

	// 自动组应强制 lazy=true 且短/未设 interval 提升到 >= 600 并错峰。
	autoInterval, _ := asPositiveInt(raw.ProxyGroup[1]["interval"])
	fallbackInterval, _ := asPositiveInt(raw.ProxyGroup[2]["interval"])
	lbInterval, _ := asPositiveInt(raw.ProxyGroup[3]["interval"])
	if raw.ProxyGroup[1]["lazy"] != true || autoInterval < 600 {
		t.Fatalf("unexpected url-test tuning: %v", raw.ProxyGroup[1])
	}
	if raw.ProxyGroup[2]["lazy"] != true || fallbackInterval < 600 {
		t.Fatalf("unexpected fallback tuning: %v", raw.ProxyGroup[2])
	}
	if autoInterval == fallbackInterval {
		t.Fatalf("expected staggered intervals for auto groups, both got %d", autoInterval)
	}
	if raw.ProxyGroup[3]["lazy"] != true || lbInterval != 900 {
		t.Fatalf("expected existing >=600 interval preserved for load-balance, got %v", raw.ProxyGroup[3])
	}

	// 启用的 proxy-provider 应强制 lazy=true 且 interval 错峰 >= 600。
	hcA := raw.ProxyProvider["ProviderA"]["health-check"].(map[string]any)
	hcB := raw.ProxyProvider["ProviderB"]["health-check"].(map[string]any)
	hcDisabled := raw.ProxyProvider["ProviderDisabled"]["health-check"].(map[string]any)
	intA, _ := asPositiveInt(hcA["interval"])
	intB, _ := asPositiveInt(hcB["interval"])
	if hcA["lazy"] != true || intA < 600 {
		t.Fatalf("unexpected ProviderA health-check tuning: %v", hcA)
	}
	if hcB["lazy"] != true || intB < 600 {
		t.Fatalf("unexpected ProviderB health-check tuning: %v", hcB)
	}
	if intA == intB {
		t.Fatalf("expected staggered intervals for providers, both got %d", intA)
	}
	if hcDisabled["lazy"] != false {
		t.Fatalf("disabled provider health-check should remain untouched, got %v", hcDisabled)
	}
}

func TestTrimMemoryPreservesCompiledGeoSiteMatchersWithoutDiskReload(t *testing.T) {
	source := geoSource("geosite", "GEOSITE,cn")
	source = append(source, []byte("dns: {enable: true, enhanced-mode: redir-host, nameserver: [127.0.0.1]}\n")...)
	compiled, directory := compileGeoFixture(t, source)

	rt, err := StartRuntime(compiled, directory, "")
	if err != nil {
		t.Fatalf("StartRuntime failed: %v", err)
	}
	defer rt.Stop()

	// 删除会话目录中的 GeoSite.dat，验证运行期 TrimMemory 绝不会清空已编译的 SuccinctMatcherGroup 导致重读磁盘。
	sessionGeoSite := filepath.Join(rt.geo.home, "GeoSite.dat")
	if err := os.Remove(sessionGeoSite); err != nil {
		t.Fatalf("expected staged GeoSite.dat in session home: %v", err)
	}

	TrimMemory(false)
	ReleaseIdleMemory()

	matcher, err := geodata.LoadGeoSiteMatcher("cn")
	if err != nil || matcher == nil {
		t.Fatalf("compiled GeoSite matcher was wiped by TrimMemory: err=%v", err)
	}
}

func TestLargeYAMLRuleProviderPrecompilesToMRSAndUpgradesGeoIPToMMDB(t *testing.T) {
	var yamlRules strings.Builder
	yamlRules.WriteString("payload:\n")
	for i := 0; i < 2500; i++ {
		yamlRules.WriteString("  - '+.node-")
		yamlRules.WriteString(string(rune('a' + (i % 26))))
		yamlRules.WriteString("-")
		yamlRules.WriteString(string(rune('0' + ((i / 1000) % 10))))
		yamlRules.WriteString(string(rune('0' + ((i / 100) % 10))))
		yamlRules.WriteString(string(rune('0' + ((i / 10) % 10))))
		yamlRules.WriteString(string(rune('0' + (i % 10))))
		yamlRules.WriteString(".synthetic.test'\n")
	}
	rawRuleBytes := []byte(yamlRules.String())

	source := []byte(`mode: rule
geodata-mode: true
rule-providers:
  bigDomains:
    type: http
    url: https://fixture.invalid/big.yaml
    behavior: domain
    format: yaml
dns:
  enable: true
  nameserver: [127.0.0.1]
rules:
  - RULE-SET,bigDomains,DIRECT
  - GEOIP,CN,DIRECT
  - MATCH,REJECT
`)
	dir := t.TempDir()
	if err := os.MkdirAll(filepath.Join(dir, "resources"), 0700); err != nil {
		t.Fatal(err)
	}
	ruleFilename := resourceFilename("rule", "bigDomains")
	if err := os.WriteFile(filepath.Join(dir, "resources", ruleFilename), rawRuleBytes, 0600); err != nil {
		t.Fatal(err)
	}
	// 仅暂存 Country.mmdb（不暂存 16M GeoIP.dat），验证 apple-tunnel 自动降级为 geodata-mode: false (mmap)。
	stageGeoFixture(t, dir, "mmdb", geoFixture(t, "mmdb"))

	compiled, _, err := CompileResourceConfigurationForTarget(source, dir, TargetAppleTunnel)
	if err != nil {
		t.Fatalf("CompileResourceConfigurationForTarget failed: %v diag=%s", err, string(LastResourceDiagnosticJSON()))
	}

	compiledText := string(compiled)
	if !strings.Contains(compiledText, "geodata-mode: false") {
		t.Fatalf("expected apple-tunnel compilation to switch geodata-mode to false, got:\n%s", compiledText)
	}
	stagedManifest, err := decodeStagedRulesManifest(compiled)
	if err != nil || stagedManifest == nil || len(stagedManifest.Files) != 1 {
		t.Fatalf("expected 1 staged rule entry, got manifest=%v err=%v", stagedManifest, err)
	}
	entry := stagedManifest.Files[0]
	if entry.Format != "mrs" || entry.RuleCount != 2500 {
		t.Fatalf("expected precompiled format=mrs ruleCount=2500, got %+v", entry)
	}
	if entry.ByteCount >= len(rawRuleBytes) {
		t.Fatalf("expected precompiled .mrs (%d B) smaller than source YAML (%d B)", entry.ByteCount, len(rawRuleBytes))
	}

	invBytes, err := DescribeResources(source, compiled)
	if err != nil {
		t.Fatalf("DescribeResources failed: %v", err)
	}
	if !strings.Contains(string(invBytes), `"Country.mmdb"`) || !strings.Contains(string(invBytes), `"preparedPayloadCount":2500`) {
		t.Fatalf("unexpected inventory output: %s", string(invBytes))
	}

	rt, err := StartRuntime(compiled, dir, "")
	if err != nil {
		t.Fatalf("StartRuntime failed on precompiled .mrs + mmdb config: %v", err)
	}
	_ = rt.Stop()
}

func TestDarwinParseNetworkResolvesAddressFamily(t *testing.T) {
	v4 := netip.MustParseAddr("198.51.100.10")
	v6 := netip.MustParseAddr("2001:db8::10")
	v4Mapped := netip.AddrFrom16(v4.As16())
	if got := dialer.ParseNetwork("udp", v4); got != "udp4" {
		t.Fatalf("expected udp4 for IPv4, got %s", got)
	}
	if got := dialer.ParseNetwork("udp", v4Mapped); got != "udp4" {
		t.Fatalf("expected udp4 for IPv4-mapped IPv6, got %s", got)
	}
	if got := dialer.ParseNetwork("udp", v6); got != "udp6" {
		t.Fatalf("expected udp6 for IPv6, got %s", got)
	}
	if got := dialer.ParseNetwork("udp4", v6); got != "udp4" {
		t.Fatalf("explicit suffix should be preserved, got %s", got)
	}
	if got := dialer.ParseNetwork("udp", netip.Addr{}); got != "udp" {
		t.Fatalf("invalid addr should preserve network, got %s", got)
	}
}

func TestRuntimeIPv6FlagAndAnyPort53DNSHijack(t *testing.T) {
	v4Only := []byte("mode: rule\nipv6: false\ndns:\n  enable: true\n  enhanced-mode: fake-ip\n  nameserver: [127.0.0.1]\nrules:\n  - MATCH,DIRECT\n")
	rt, err := StartRuntime(v4Only, t.TempDir(), "")
	if err != nil {
		t.Fatalf("StartRuntime failed: %v", err)
	}
	defer rt.Stop()
	if rt.IPv6Enabled() {
		t.Fatal("expected IPv6Enabled() == false when ipv6 is false")
	}
	stackWithHandler, ok := rt.stack.(interface{ Handler() tun.Handler })
	if !ok {
		t.Fatalf("expected packet stack exposing Handler(), got %T", rt.stack)
	}
	sessionHandler, ok := stackWithHandler.Handler().(*packetSessionStackHandler)
	if !ok {
		t.Fatal("expected packetSessionStackHandler")
	}
	if len(sessionHandler.Inet6Address) != 0 {
		t.Fatalf("expected no Inet6Address when ipv6 is false, got %v", sessionHandler.Inet6Address)
	}
	if !sessionHandler.ShouldHijackDns(netip.MustParseAddrPort("198.18.0.2:53")) {
		t.Fatal("expected 198.18.0.2:53 to be hijacked")
	}
	if !sessionHandler.ShouldHijackDns(netip.MustParseAddrPort("223.5.5.5:53")) {
		t.Fatal("expected third-party IPv4 :53 to be hijacked")
	}
	// Mihomo 的 ShouldHijackDns 对 0.0.0.0:53（IsUnspecified）匹配所有 :53，验证非 53 端口绝不会被误劫持。
	if sessionHandler.ShouldHijackDns(netip.MustParseAddrPort("223.5.5.5:443")) {
		t.Fatal("did not expect non-53 port to be hijacked")
	}
}

func TestApplyLowMemoryIOSTuningDisablesTCPConcurrent(t *testing.T) {
	raw := config.DefaultRawConfig()
	raw.TCPConcurrent = true
	changes := applyLowMemoryIOSTuning(raw)
	if raw.TCPConcurrent {
		t.Fatal("expected applyLowMemoryIOSTuning to force TCPConcurrent=false")
	}
	found := false
	for _, change := range changes {
		if strings.Contains(change, "tcp-concurrent") {
			found = true
			break
		}
	}
	if !found {
		t.Fatalf("expected change log mentioning tcp-concurrent, got %v", changes)
	}
}

func TestLowMemoryMipstackTCPSlotCapacity(t *testing.T) {
	iosStack := newLowMemoryMipstackWithMode(tun.StackOptions{}, nil, true).(*lowMemoryMipstack)
	if iosStack.tcpSlots == nil || cap(iosStack.tcpSlots) != 512 {
		t.Fatalf("expected iOS tcpSlots capacity 512, got %v (cap=%d)", iosStack.tcpSlots != nil, cap(iosStack.tcpSlots))
	}
	macStack := newLowMemoryMipstackWithMode(tun.StackOptions{}, nil, false).(*lowMemoryMipstack)
	if macStack.tcpSlots != nil {
		t.Fatal("expected macOS tcpSlots to be nil")
	}
}

func TestLowMemoryMipstackGoroutineLimitConfigured(t *testing.T) {
	iosStack := newLowMemoryMipstackWithMode(tun.StackOptions{}, nil, true).(*lowMemoryMipstack)
	if iosStack.maxGoroutines != iosMaxGoroutinesForNewFlow {
		t.Fatalf("expected iOS maxGoroutines=%d, got %d", iosMaxGoroutinesForNewFlow, iosStack.maxGoroutines)
	}
	macStack := newLowMemoryMipstackWithMode(tun.StackOptions{}, nil, false).(*lowMemoryMipstack)
	if macStack.maxGoroutines != 0 {
		t.Fatalf("expected macOS maxGoroutines=0, got %d", macStack.maxGoroutines)
	}
}

func TestGoroutineSpikeSummaryFormatAndSafety(t *testing.T) {
	summary := GoroutineSpikeSummary()
	if summary == "" || len(summary) > 120 {
		t.Fatalf("unexpected summary length: %q (%d)", summary, len(summary))
	}
	if !strings.Contains(summary, "st=") || !strings.Contains(summary, "top=") {
		t.Fatalf("expected st= and top= fields in summary, got %q", summary)
	}
	for _, ch := range summary {
		isValid := (ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') || (ch >= '0' && ch <= '9') ||
			ch == '_' || ch == '.' || ch == '=' || ch == ':' || ch == ',' || ch == ' '
		if !isValid {
			t.Fatalf("unexpected unsafe character %q in summary %q", ch, summary)
		}
	}
}
