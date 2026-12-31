package corebridge

import (
	"bytes"
	"encoding/json"
	"strings"
	"testing"

	"go.yaml.in/yaml/v3"
)

func TestDualTargetAdaptationAndReport(t *testing.T) {
	original := []byte(`mixed-port: 7890
allow-lan: true
external-controller: 127.0.0.1:9090
rule-providers:
  legacy:
    type: file
    path: rules.txt
    behavior: classical
    format: text
rules:
  - DEST-PORT,443,DIRECT
  - URL-REGEX,^https://top.example.invalid,REJECT
  - RULE-SET,legacy,DIRECT
  - MATCH,REJECT
`)
	payload := strings.Join([]string{
		"URL-REGEX,^https://a.example.invalid",
		"URL-REGEX,^https://b.example.invalid",
		"URL-REGEX,^https://c.example.invalid",
		"URL-REGEX,^https://d.example.invalid",
		"URL-REGEX,^https://e.example.invalid",
		"URL-REGEX,^https://f.example.invalid",
		"URL-REGEX,^https://g.example.invalid",
		"DEST-PORT,80",
		"DOMAIN,ok.example.invalid",
	}, "\n")
	directory := stagedResources(t, original, map[string][]byte{"rule": []byte(payload)})

	tunnelYAML, tunnelReportJSON, err := CompileResourceConfigurationForTarget(original, directory, TargetAppleTunnel)
	if err != nil {
		t.Fatalf("apple-tunnel 编译失败: %v", err)
	}
	var tunnelReport AdaptationReport
	if err := json.Unmarshal(tunnelReportJSON, &tunnelReport); err != nil {
		t.Fatalf("解析隧道报告失败: %v", err)
	}
	if tunnelReport.Target != TargetAppleTunnel || !tunnelReport.DisabledInbounds || !tunnelReport.DisabledExternalController || !tunnelReport.DisabledAllowLan {
		t.Fatalf("隧道适配摘要不符合预期: %+v", tunnelReport)
	}
	if tunnelReport.DNSStrategy != "tunnel-default-nameserver" {
		t.Fatalf("隧道 DNS 策略不符合预期: %s", tunnelReport.DNSStrategy)
	}
	if !bytes.Contains(tunnelYAML, []byte("enable: true")) || !bytes.Contains(tunnelYAML, []byte("DST-PORT,443,DIRECT")) {
		t.Fatalf("隧道运行配置缺少预期适配内容")
	}

	proxyYAML, proxyReportJSON, err := CompileResourceConfigurationForTarget(original, directory, TargetMacLocalProxy)
	if err != nil {
		t.Fatalf("mac-local-proxy 编译失败: %v", err)
	}
	var proxyReport AdaptationReport
	if err := json.Unmarshal(proxyReportJSON, &proxyReport); err != nil {
		t.Fatalf("解析本地代理报告失败: %v", err)
	}
	if proxyReport.Target != TargetMacLocalProxy || proxyReport.DNSStrategy != "local-proxy-system-resolver" {
		t.Fatalf("本地代理 DNS 策略不符合预期: %+v", proxyReport)
	}
	if bytes.Contains(proxyYAML, []byte("nameserver:")) {
		t.Fatalf("未指定 DNS 时 mac-local-proxy 不应强行注入隧道默认 nameserver")
	}
	// 确认脱敏：报告中不得包含规则原文或域名
	if strings.Contains(string(proxyReportJSON), "example.invalid") {
		t.Fatalf("适配报告泄露了规则原文域名")
	}
	// 顶层 1 条 + rule-provider 7 条 URL-REGEX = 8 条跳过；DEST-PORT 共 2 条转换
	totalSkipped := 0
	for _, item := range proxyReport.SkippedRules {
		totalSkipped += item.Count
	}
	totalConverted := 0
	for _, item := range proxyReport.ConvertedAliases {
		totalConverted += item.Count
	}
	if totalSkipped != 8 || totalConverted != 2 {
		t.Fatalf("统计不正确: skipped=%d converted=%d", totalSkipped, totalConverted)
	}
}

func TestTopLevelOnlyUnsupportedRulesRejected(t *testing.T) {
	original := []byte("rules:\n  - URL-REGEX,^https://only.example.invalid,REJECT\n")
	if _, _, err := CompileResourceConfigurationForTarget(original, t.TempDir(), TargetMacLocalProxy); err == nil {
		t.Fatal("整组顶层规则被跳过清空后不应被静默接受")
	}
}

func TestAppleTunnelInjectsSafeDefaultsWithoutOverridingSource(t *testing.T) {
	minimal := []byte("mode: rule\nrules:\n  - MATCH,DIRECT\n")
	compiled, _, err := CompileResourceConfigurationForTarget(minimal, t.TempDir(), TargetAppleTunnel)
	if err != nil {
		t.Fatalf("编译最小配置失败: %v", err)
	}
	text := string(compiled)
	for _, expected := range []string{"enhanced-mode: fake-ip", "fake-ip-range: 198.18.0.1/16", "fake-ip-filter:", "sniffer:", "parse-pure-ip: true", "override-destination: false"} {
		if !strings.Contains(text, expected) {
			t.Fatalf("apple-tunnel 缺少默认适配项 %q:\n%s", expected, text)
		}
	}

	explicit := []byte(`mode: rule
ipv6: true
dns:
  enable: true
  ipv6: true
  enhanced-mode: redir-host
  nameserver: [127.0.0.1]
sniffer:
  enable: false
rules:
  - MATCH,DIRECT
`)
	// 宿主默认核心设置（显式传入 DefaultCoreCompileOptions JSON）：直接覆盖 ipv6、log-level、unified-delay、tcp-concurrent、保活、指纹、进程模式、Fake-IP 与 sniffer。
	defaultOptsJSON, err := json.Marshal(DefaultCoreCompileOptions())
	if err != nil {
		t.Fatalf("序列化默认核心设置失败: %v", err)
	}
	defaultCompiled, _, err := CompileResourceConfigurationWithOptions(explicit, t.TempDir(), TargetAppleTunnel, defaultOptsJSON)
	if err != nil {
		t.Fatalf("默认覆写编译失败: %v", err)
	}
	defaultText := string(defaultCompiled)
	for _, want := range []string{
		"log-level: warning",
		"ipv6: false",
		"unified-delay: true",
		"tcp-concurrent: true",
		"keep-alive-interval: 30",
		"keep-alive-idle: 600",
		"global-client-fingerprint: chrome",
		"find-process-mode: \"off\"",
		"geodata-loader: memconservative",
		"enhanced-mode: fake-ip",
		"fake-ip-range: 198.18.0.1/16",
		"use-hosts: true",
		"use-system-hosts: true",
		"respect-rules: false",
		"prefer-h3: false",
		"cache-algorithm: arc",
		"force-dns-mapping: true",
		"parse-pure-ip: true",
		"override-destination: false",
	} {
		if !strings.Contains(defaultText, want) {
			t.Fatalf("默认覆写缺少预期项 %q:\n%s", want, defaultText)
		}
	}
	if strings.Contains(defaultText, "ipv6: true") {
		t.Fatalf("默认核心设置应强制禁用 ipv6 与 dns.ipv6:\n%s", defaultText)
	}

	// 未传选项（optionsJSON == nil）：底层 Go 编译 API 保留源配置显式声明的 ipv6、enhanced-mode 与 sniffer。
	noOptsCompiled, _, err := CompileResourceConfigurationWithOptions(explicit, t.TempDir(), TargetAppleTunnel, nil)
	if err != nil {
		t.Fatalf("无选项编译失败: %v", err)
	}
	noOptsText := string(noOptsCompiled)
	if !strings.Contains(noOptsText, "ipv6: true") || !strings.Contains(noOptsText, "enhanced-mode: redir-host") || !strings.Contains(noOptsText, "enable: false") {
		t.Fatalf("无选项模式不应覆盖源配置显式声明:\n%s", noOptsText)
	}

	// follow 模式：保留源配置显式声明的 ipv6、enhanced-mode 与 sniffer。
	followOpts := []byte(`{"logLevel":"follow","ipv6":"follow","unifiedDelay":"follow","tcpConcurrent":"follow","keepAliveIntervalSeconds":0,"keepAliveIdleSeconds":0,"globalClientFingerprint":"follow","findProcessMode":"follow","geodataMode":"follow","dnsOverrideEnabled":false,"dnsEnhancedMode":"follow","dnsUseHosts":"follow","dnsUseSystemHosts":"follow","dnsRespectRules":"follow","dnsPreferH3":"follow","dnsCacheAlgorithm":"follow","overrideNameservers":false,"sniffer":"follow","snifferForceDNSMapping":"follow","snifferParsePureIP":"follow","snifferOverrideDestination":"follow"}`)
	followCompiled, _, err := CompileResourceConfigurationWithOptions(explicit, t.TempDir(), TargetAppleTunnel, followOpts)
	if err != nil {
		t.Fatalf("follow 编译失败: %v", err)
	}
	followText := string(followCompiled)
	if !strings.Contains(followText, "ipv6: true") || !strings.Contains(followText, "enhanced-mode: redir-host") || !strings.Contains(followText, "enable: false") {
		t.Fatalf("follow 模式不应覆盖源配置显式声明:\n%s", followText)
	}

	// 显式自定义全部新增覆写项（含自定义上游 DNS、Fake-IP 过滤追加、respect-rules、sniffer 协议筛选）。
	customOpts := []byte(`{
		"logLevel":"debug",
		"ipv6":"enabled",
		"unifiedDelay":"disabled",
		"tcpConcurrent":"enabled",
		"keepAliveIntervalSeconds":60,
		"keepAliveIdleSeconds":300,
		"globalClientFingerprint":"safari",
		"findProcessMode":"strict",
		"geodataMode":"follow",
		"geodataLoader":"standard",
		"dnsOverrideEnabled":true,
		"dnsEnhancedMode":"fakeIP",
		"fakeIPRange":"198.18.0.1/16",
		"dnsUseHosts":"disabled",
		"dnsUseSystemHosts":"disabled",
		"dnsRespectRules":"enabled",
		"dnsPreferH3":"enabled",
		"dnsCacheAlgorithm":"lru",
		"overrideNameservers":true,
		"defaultNameservers":["223.6.6.6"],
		"nameservers":["https://dns.alidns.com/dns-query"],
		"fallbackNameservers":["https://1.1.1.1/dns-query"],
		"customFakeIPFilter":["+.custom.internal"],
		"sniffer":"enabled",
		"snifferForceDNSMapping":"disabled",
		"snifferParsePureIP":"disabled",
		"snifferOverrideDestination":"enabled",
		"snifferHTTP":true,
		"snifferTLS":true,
		"snifferQUIC":false
	}`)
	customCompiled, _, err := CompileResourceConfigurationWithOptions(minimal, t.TempDir(), TargetAppleTunnel, customOpts)
	if err != nil {
		t.Fatalf("自定义覆写编译失败: %v", err)
	}
	customText := string(customCompiled)
	for _, want := range []string{
		"log-level: debug",
		"ipv6: true",
		"unified-delay: false",
		"tcp-concurrent: true",
		"keep-alive-interval: 60",
		"keep-alive-idle: 300",
		"global-client-fingerprint: safari",
		"find-process-mode: strict",
		"geodata-loader: standard",
		"enhanced-mode: fake-ip",
		"use-hosts: false",
		"use-system-hosts: false",
		"respect-rules: true",
		"prefer-h3: true",
		"cache-algorithm: lru",
		"223.6.6.6",
		"proxy-server-nameserver:",
		"https://1.1.1.1/dns-query",
		"+.custom.internal",
		"force-dns-mapping: false",
		"parse-pure-ip: false",
		"override-destination: true",
	} {
		if !strings.Contains(customText, want) {
			t.Fatalf("自定义覆写缺少预期项 %q:\n%s", want, customText)
		}
	}
	if strings.Contains(customText, "QUIC:") {
		t.Fatalf("关闭 snifferQUIC 后不应包含 QUIC 嗅探段:\n%s", customText)
	}

	macCompiled, _, err := CompileResourceConfigurationWithOptions(minimal, t.TempDir(), TargetMacLocalProxy, defaultOptsJSON)
	if err != nil {
		t.Fatalf("编译 mac-local-proxy 失败: %v", err)
	}
	macText := string(macCompiled)
	if strings.Contains(macText, "fake-ip-range:") {
		t.Fatalf("mac-local-proxy 不应强行注入隧道 Fake-IP:\n%s", macText)
	}
	if !strings.Contains(macText, "ipv6: false") || !strings.Contains(macText, "log-level: warning") || !strings.Contains(macText, "global-client-fingerprint: chrome") || !strings.Contains(macText, "sniffer:") {
		t.Fatalf("mac-local-proxy 默认核心设置应覆写 ipv6 / log-level / fingerprint / sniffer:\n%s", macText)
	}

	macFollowCompiled, _, err := CompileResourceConfigurationWithOptions(minimal, t.TempDir(), TargetMacLocalProxy, followOpts)
	if err != nil {
		t.Fatalf("编译 mac-local-proxy (follow) 失败: %v", err)
	}
	macFollowText := string(macFollowCompiled)
	if strings.Contains(macFollowText, "fake-ip-range:") || strings.Contains(macFollowText, "sniffer:") {
		t.Fatalf("mac-local-proxy follow 模式不应强行注入 Fake-IP/Sniffer:\n%s", macFollowText)
	}
}

func TestTunnelDNSHardeningAppendsUDPFallbackOnlyWhenNotCustomOrFollow(t *testing.T) {
	pureEncrypted := []byte(`mode: rule
dns:
  enable: true
  enhanced-mode: fake-ip
  default-nameserver:
    - tls://223.5.5.5
  nameserver:
    - https://doh.pub/dns-query
    - https://dns.alidns.com/dns-query
rules:
  - MATCH,DIRECT
`)
	defaultOptsJSON, err := json.Marshal(DefaultCoreCompileOptions())
	if err != nil {
		t.Fatalf("序列化默认核心设置失败: %v", err)
	}
	defaultCompiled, _, err := CompileResourceConfigurationWithOptions(pureEncrypted, t.TempDir(), TargetAppleTunnel, defaultOptsJSON)
	if err != nil {
		t.Fatalf("默认覆写编译失败: %v", err)
	}
	var parsedDefault map[string]any
	if err := yaml.Unmarshal(defaultCompiled, &parsedDefault); err != nil {
		t.Fatalf("解析默认覆写配置失败: %v", err)
	}
	defaultDNS, _ := parsedDefault["dns"].(map[string]any)
	for _, field := range []string{"default-nameserver", "nameserver"} {
		entries, _ := defaultDNS[field].([]any)
		found := map[string]bool{}
		for _, item := range entries {
			if s, ok := item.(string); ok {
				found[s] = true
			}
		}
		if !found["223.5.5.5"] || !found["119.29.29.29"] {
			t.Fatalf("默认模式 %s 应补齐 223.5.5.5 与 119.29.29.29，实际: %v", field, entries)
		}
	}

	customOpts := DefaultCoreCompileOptions()
	customOpts.OverrideNameservers = true
	customOpts.DefaultNameservers = []string{"tls://223.6.6.6"}
	customOpts.Nameservers = []string{"https://doh.pub/dns-query"}
	customOptsJSON, err := json.Marshal(customOpts)
	if err != nil {
		t.Fatalf("序列化自定义 DNS 选项失败: %v", err)
	}
	customCompiled, _, err := CompileResourceConfigurationWithOptions(pureEncrypted, t.TempDir(), TargetAppleTunnel, customOptsJSON)
	if err != nil {
		t.Fatalf("自定义 DNS 编译失败: %v", err)
	}
	customText := string(customCompiled)
	if strings.Contains(customText, "- 223.5.5.5") || strings.Contains(customText, "- 119.29.29.29") {
		t.Fatalf("自定义上游 DNS 模式不应强行注入无状态 UDP 兜底:\n%s", customText)
	}

	followOpts := DefaultCoreCompileOptions()
	followOpts.DNSOverrideEnabled = false
	followOptsJSON, err := json.Marshal(followOpts)
	if err != nil {
		t.Fatalf("序列化关闭 DNS 覆写选项失败: %v", err)
	}
	followCompiled, _, err := CompileResourceConfigurationWithOptions(pureEncrypted, t.TempDir(), TargetAppleTunnel, followOptsJSON)
	if err != nil {
		t.Fatalf("关闭 DNS 覆写编译失败: %v", err)
	}
	followText := string(followCompiled)
	if strings.Contains(followText, "- 223.5.5.5") || strings.Contains(followText, "- 119.29.29.29") {
		t.Fatalf("关闭 DNS 覆写（follow）模式不应强行注入无状态 UDP 兜底:\n%s", followText)
	}
}
