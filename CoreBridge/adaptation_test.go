package corebridge

import (
	"bytes"
	"encoding/json"
	"strings"
	"testing"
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
