package corebridge

import (
	"bytes"
	"context"
	"encoding/base64"
	"errors"
	"io"
	"net"
	"net/netip"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/metacubex/mihomo/component/resolver"
	"go.yaml.in/yaml/v3"
)

const resourceConfiguration = `mode: rule
ipv6: true
proxy-providers:
  remote:
    type: http
    url: https://example.invalid/nodes?token=synthetic-source
    path: /untrusted/path
    header:
      Authorization: ["Bearer synthetic-header"]
proxy-groups:
  - name: Policy
    type: select
    use: [remote]
rule-providers:
  routes:
    type: file
    path: ./rules/routes.txt
    behavior: ipcidr
    format: text
rules:
  - RULE-SET,routes,Policy
  - MATCH,REJECT
hosts:
  echo.velune.test: 127.0.0.1
dns:
  enable: true
  enhanced-mode: redir-host
  nameserver: [127.0.0.1]
`

func stagedResources(t *testing.T, configuration []byte, content map[string][]byte) string {
	t.Helper()
	plan, err := PlanResources(configuration)
	if err != nil {
		t.Fatal(err)
	}
	directory := t.TempDir()
	if err := os.Mkdir(filepath.Join(directory, "resources"), 0700); err != nil {
		t.Fatal(err)
	}
	for _, request := range plan.Resources {
		if value, ok := content[request.Kind]; ok {
			if err := os.WriteFile(filepath.Join(directory, "resources", request.Filename), value, 0600); err != nil {
				t.Fatal(err)
			}
		}
	}
	return directory
}

func TestResourcePlanAndFrozenRuntimeTraffic(t *testing.T) {
	original := []byte(resourceConfiguration)
	saved := bytes.Clone(original)
	plan, err := PlanResources(original)
	if err != nil || len(plan.Resources) != 2 {
		t.Fatal("resource plan failed", err)
	}
	if len(plan.Resources[0].Filename) != 68 || plan.Resources[0].Headers["Authorization"][0] != "Bearer synthetic-header" || plan.Resources[1].Source != "rules/routes.txt" {
		t.Fatal("resource plan mismatch")
	}
	directory := stagedResources(t, original, map[string][]byte{
		"proxy": []byte("proxies:\n  - name: fixture-direct\n    type: direct\n"),
		"rule":  []byte("# local rule fixture\n// ignored comment\n127.0.0.1/32\n"),
	})
	compiled, err := CompileResourceConfiguration(original, directory)
	if err != nil {
		t.Fatal(err)
	}
	if !bytes.Equal(original, saved) || bytes.Contains(compiled, []byte("synthetic-source")) || bytes.Contains(compiled, []byte("synthetic-header")) {
		t.Fatal("source modified or source credential retained in frozen config")
	}
	frozenPlan, err := PlanResources(compiled)
	if err != nil || len(frozenPlan.Resources) != 0 {
		t.Fatal("frozen configuration still requires external resources")
	}
	var frozen map[string]any
	if err := yaml.Unmarshal(compiled, &frozen); err != nil {
		t.Fatal(err)
	}

	listener, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer listener.Close()
	go func() {
		conn, err := listener.Accept()
		if err != nil {
			return
		}
		defer conn.Close()
		io.Copy(conn, conn)
	}()
	runtime, err := StartRuntime(compiled, t.TempDir(), "")
	if err != nil {
		t.Fatal(err)
	}
	client := connectedClient(t, runtime)
	synthetic := netip.MustParseAddr("192.0.2.20")
	resolver.InsertHostByIP(synthetic, "echo.velune.test")
	target := netip.MustParseAddrPort(listener.Addr().String())
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	conn, err := client.DialTCP(ctx, "tcp4", netip.AddrPort{}, netip.AddrPortFrom(synthetic, target.Port()))
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()
	conn.SetDeadline(time.Now().Add(5 * time.Second))
	if _, err := conn.Write([]byte("prepared-provider")); err != nil {
		t.Fatal(err)
	}
	output := make([]byte, len("prepared-provider"))
	if _, err := io.ReadFull(conn, output); err != nil || string(output) != "prepared-provider" {
		t.Fatal("provider route did not carry TCP", err)
	}
}

func TestResourceFailuresAndIsolation(t *testing.T) {
	original := []byte(resourceConfiguration)
	directory := stagedResources(t, original, map[string][]byte{"proxy": []byte("proxies: [invalid]")})
	if _, err := CompileResourceConfiguration(original, directory); err == nil {
		t.Fatal("missing or invalid resources accepted")
	}
	directory = stagedResources(t, original, map[string][]byte{"proxy": []byte("proxies: []"), "rule": []byte("192.0.2.0/24")})
	if _, err := CompileResourceConfiguration(original, directory); !errors.Is(err, ErrResource) {
		t.Fatal("empty nodes accepted", err)
	}
	directory = stagedResources(t, original, map[string][]byte{"proxy": []byte("proxies:\n - name: node\n   type: direct"), "rule": []byte("not-a-cidr")})
	if _, err := CompileResourceConfiguration(original, directory); !errors.Is(err, ErrResource) {
		t.Fatal("invalid rule was silently dropped", err)
	}
	plan, _ := PlanResources(original)
	file := filepath.Join(directory, "resources", plan.Resources[0].Filename)
	os.Remove(file)
	outside := filepath.Join(directory, "outside")
	os.WriteFile(outside, []byte("proxies: []"), 0600)
	if err := os.Symlink(outside, file); err != nil {
		t.Fatal(err)
	}
	if _, err := CompileResourceConfiguration(original, directory); !errors.Is(err, ErrResource) {
		t.Fatal("symlink resource accepted", err)
	}
	if _, err := ValidateConfiguration(staticConfiguration(), t.TempDir()); err != nil {
		t.Fatal("failed preparation poisoned later validation", err)
	}
}

func TestResourcePlanLimitsAndUnsupportedInputs(t *testing.T) {
	for _, item := range []struct {
		value       string
		unsupported bool
	}{
		{"type: http\n    url: file:///private/secret", false},
		{"type: file\n    path: ../secret", false},
		{"type: file\n    path: /private/secret", false},
		{"type: http\n    url: https://user:password@example.invalid/nodes", false},
		{"type: http\n    url: https://example.invalid/nodes\n    age-secret-key: AGE-SECRET-KEY-SYNTHETIC", true},
		{"type: ftp\n    url: https://example.invalid/nodes", true},
		{"type: http\n    url: https://example.invalid/nodes\n    size-limit: -1", false},
		{"type: http\n    url: https://example.invalid/nodes\n    header: {Host: [other.invalid]}", false},
	} {
		_, err := PlanResources([]byte("proxy-providers:\n  nodes:\n    " + item.value + "\n"))
		if err == nil {
			t.Fatal("unsafe resource accepted")
		}
		if item.unsupported && !errors.Is(err, ErrResourceUnsupported) {
			t.Fatal("wrong unsupported classification", err)
		}
		if strings.Contains(err.Error(), "password") {
			t.Fatal("error leaked source")
		}
	}
	_, err := PlanResources([]byte("rule-providers:\n  rule:\n    type: http\n    format: mrs\n    url: https://example.invalid/rules\n"))
	if !errors.Is(err, ErrResourceUnsupported) {
		t.Fatal("unbounded binary format accepted", err)
	}
}

func TestResourceYAMLAnchorsAndCompiledSizeBound(t *testing.T) {
	original := []byte("rule-providers:\n  routes:\n    type: file\n    path: rules.yaml\n    behavior: domain\nrules:\n - RULE-SET,routes,DIRECT\n")
	for _, body := range [][]byte{[]byte("payload: &cycle [*cycle]"), []byte("payload: [example.com]\n---\npayload: [other.com]")} {
		directory := stagedResources(t, original, map[string][]byte{"rule": body})
		if _, err := CompileResourceConfiguration(original, directory); err == nil {
			t.Fatal("invalid resource document accepted")
		}
	}
	directory := stagedResources(t, original, map[string][]byte{"rule": []byte("payload: ['" + strings.Repeat("x", MaxConfigurationSize) + "']")})
	if _, err := CompileResourceConfiguration(original, directory); !errors.Is(err, ErrConfigurationLimit) {
		t.Fatal("expanded runtime size bound missing", err)
	}
}

func TestTunnelRuleCompatibility(t *testing.T) {
	original := []byte("rule-providers:\n  test: {type: file, path: rules.txt, behavior: classical, format: text}\nrules: [\"RULE-SET,test,DIRECT\", \"MATCH,REJECT\"]\n")
	compile := func(payload string) ([]byte, error) {
		directory := stagedResources(t, original, map[string][]byte{"rule": []byte(payload)})
		return CompileResourceConfiguration(original, directory)
	}
	compiled, err := compile("URL-REGEX,^https://example.invalid\nDEST-PORT,443\nDOMAIN,example.invalid\n")
	if err != nil {
		t.Fatal(err)
	}
	for _, want := range []string{"# velune-skipped-url-regex: 1\n", "DST-PORT,443", "DOMAIN,example.invalid", "enable: true"} {
		if !bytes.Contains(compiled, []byte(want)) {
			t.Errorf("missing %q", want)
		}
	}
	for _, bad := range []string{"URL-REGEX,abc", "DOMAIN,example.invalid\nUNKNOWN,x", "DOMAIN,example.invalid\nURL-REGEX,"} {
		if _, err := compile(bad); err == nil {
			t.Error("unexpectedly accepted invalid rule set")
		}
	}
}

func TestResourcePlanAcceptsClashVergeProxyAndCaseVariants(t *testing.T) {
	source := []byte(`mode: rule
proxy-providers:
  nodes:
    type: HTTP
    url: https://example.invalid/nodes
    proxy: 节点选择
    age-secret-key:
proxy-groups:
  - name: 节点选择
    type: select
    use: [nodes]
rule-providers:
  domainRules:
    type: HTTP
    url: https://example.invalid/domain.yml
    behavior: DOMAIN
    format: YML
    proxy:
  cidrRules:
    type: FILE
    path: rules/cidr.txt
    behavior: IPCIDR
    format: TEXT
    proxy: DIRECT
  yamlRules:
    type: FILE
    path: rules/list.yaml
    behavior: CLASSICAL
    format: YAML
    proxy: 节点选择
rules:
  - RULE-SET,domainRules,节点选择
  - RULE-SET,cidrRules,DIRECT
  - RULE-SET,yamlRules,DIRECT
  - MATCH,REJECT
`)
	plan, err := PlanResources(source)
	if err != nil {
		t.Fatalf("expected Clash Verge resource config to be planned, got: %v", err)
	}
	if len(plan.Resources) != 4 {
		t.Fatalf("expected 4 resources, got %d", len(plan.Resources))
	}
	directory := t.TempDir()
	if err := os.Mkdir(filepath.Join(directory, "resources"), 0700); err != nil {
		t.Fatal(err)
	}
	payloads := map[string][]byte{
		"nodes":       []byte("proxies:\n  - name: synthetic-direct\n    type: direct\n"),
		"domainRules": []byte("payload:\n  - '+.example.invalid'\n"),
		"cidrRules":   []byte("192.0.2.0/24\n"),
		"yamlRules":   []byte("payload:\n  - DOMAIN,test.invalid\n"),
	}
	for _, req := range plan.Resources {
		if err := os.WriteFile(filepath.Join(directory, "resources", req.Filename), payloads[req.Name], 0600); err != nil {
			t.Fatal(err)
		}
	}
	compiled, _, err := CompileResourceConfigurationForTarget(source, directory, TargetMacLocalProxy)
	if err != nil {
		t.Fatalf("compile failed: %v", err)
	}
	if bytes.Contains(compiled, []byte("proxy:")) || bytes.Contains(compiled, []byte("age-secret-key:")) {
		t.Fatal("compiled configuration retained provider download fields")
	}
	inventoryBytes, err := DescribeResources(source, compiled)
	if err != nil {
		t.Fatalf("DescribeResources failed: %v", err)
	}
	if !bytes.Contains(inventoryBytes, []byte(`"domainRules"`)) || !bytes.Contains(inventoryBytes, []byte(`"format":"yaml"`)) {
		t.Fatalf("unexpected inventory output: %s", string(inventoryBytes))
	}
}

func TestResourceCompatibilityDeduplicationBOMAndBase64(t *testing.T) {
	// 1. 规则集含重复域名与可合并 CIDR 时不得因 provider.Count() < count 误杀。
	dedupConfig := []byte(`mode: rule
rule-providers:
  dupDomains:
    type: file
    path: domains.yaml
    behavior: domain
    header:
      Accept-Encoding: [gzip]
  mergeCIDR:
    type: file
    path: cidr.txt
    behavior: ipcidr
rules:
  - RULE-SET,dupDomains,DIRECT
  - RULE-SET,mergeCIDR,DIRECT
  - MATCH,REJECT
`)
	plan, err := PlanResources(dedupConfig)
	if err != nil {
		t.Fatalf("expected Accept-Encoding header to be ignored safely, got: %v", err)
	}
	dir := t.TempDir()
	if err := os.Mkdir(filepath.Join(dir, "resources"), 0700); err != nil {
		t.Fatal(err)
	}
	payloads := map[string][]byte{
		// UTF-8 BOM + 注释 + 引号 + 重复域名
		"dupDomains": append([]byte{0xEF, 0xBB, 0xBF}, []byte("payload:\n  - 'example.test'\n  - \"example.test\"\n  - '+.sub.test'\n")...),
		// 漏写 format: text 的纯文本 CIDR，且包含相邻可合并网段与注释行
		"mergeCIDR": append([]byte{0xEF, 0xBB, 0xBF}, []byte("# comment\n; semicolon\n192.0.2.0/25\n192.0.2.128/25\n")...),
	}
	for _, req := range plan.Resources {
		if _, exists := req.Headers["Accept-Encoding"]; exists {
			t.Fatal("Accept-Encoding should have been stripped")
		}
		if err := os.WriteFile(filepath.Join(dir, "resources", req.Filename), payloads[req.Name], 0600); err != nil {
			t.Fatal(err)
		}
	}
	if _, err := CompileResourceConfiguration(dedupConfig, dir); err != nil {
		t.Fatalf("expected deduplicated/merged rule-providers to compile, got: %v", err)
	}

	// 2. Base64 编码节点 URI 格式的 proxy-provider 可正常解析与编译。
	rawURI := "ss://YWVzLTI1Ni1nY206c3ludGhldGljLXBhc3M=@192.0.2.10:8388#synthetic-node"
	b64Nodes := base64.StdEncoding.EncodeToString([]byte(rawURI))
	proxyConfig := []byte(`mode: rule
proxy-providers:
  remoteNodes:
    type: file
    path: nodes.txt
proxy-groups:
  - name: Policy
    type: select
    use: [remoteNodes]
rules:
  - MATCH,Policy
`)
	pPlan, err := PlanResources(proxyConfig)
	if err != nil {
		t.Fatal(err)
	}
	pDir := t.TempDir()
	if err := os.Mkdir(filepath.Join(pDir, "resources"), 0700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(pDir, "resources", pPlan.Resources[0].Filename), []byte(b64Nodes), 0600); err != nil {
		t.Fatal(err)
	}
	if _, err := CompileResourceConfiguration(proxyConfig, pDir); err != nil {
		t.Fatalf("expected base64 proxy-provider to compile, got: %v", err)
	}

	// 3. 显式空规则集占位可通过，Host 危险头仍被拒绝。
	emptyRuleConfig := []byte(`mode: rule
rule-providers:
  emptyClassical:
    type: file
    path: empty.yaml
    behavior: classical
rules:
  - RULE-SET,emptyClassical,DIRECT
  - MATCH,REJECT
`)
	ePlan, err := PlanResources(emptyRuleConfig)
	if err != nil {
		t.Fatal(err)
	}
	eDir := t.TempDir()
	if err := os.Mkdir(filepath.Join(eDir, "resources"), 0700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(eDir, "resources", ePlan.Resources[0].Filename), []byte("payload: []\n"), 0600); err != nil {
		t.Fatal(err)
	}
	if _, err := CompileResourceConfiguration(emptyRuleConfig, eDir); err != nil {
		t.Fatalf("expected empty placeholder classical rule-provider to compile, got: %v", err)
	}
}

func TestLargeExpandedRuleSetExceedingLegacyFourMiBAndCountLimits(t *testing.T) {
	// 构造 70 个 rule-providers（超过旧 64 上限），展开后规则总大小超过旧 4 MiB 与 100,000 YAML 节点上限。
	var cfg strings.Builder
	cfg.WriteString("mode: rule\nrule-providers:\n")
	for i := 0; i < 70; i++ {
		cfg.WriteString("  p")
		cfg.WriteString(string(rune('0' + (i / 10))))
		cfg.WriteString(string(rune('0' + (i % 10))))
		cfg.WriteString(":\n    type: file\n    path: rules/")
		cfg.WriteString(string(rune('0' + (i / 10))))
		cfg.WriteString(string(rune('0' + (i % 10))))
		cfg.WriteString(".yaml\n    behavior: domain\n")
	}
	cfg.WriteString("rules:\n")
	for i := 0; i < 70; i++ {
		cfg.WriteString("  - RULE-SET,p")
		cfg.WriteString(string(rune('0' + (i / 10))))
		cfg.WriteString(string(rune('0' + (i % 10))))
		cfg.WriteString(",DIRECT\n")
	}
	cfg.WriteString("  - MATCH,REJECT\n")
	source := []byte(cfg.String())
	plan, err := PlanResources(source)
	if err != nil {
		t.Fatalf("expected 70 rule-providers to pass PlanResources, got: %v", err)
	}
	if len(plan.Resources) != 70 {
		t.Fatalf("expected 70 planned resources, got %d", len(plan.Resources))
	}
	dir := t.TempDir()
	if err := os.Mkdir(filepath.Join(dir, "resources"), 0700); err != nil {
		t.Fatal(err)
	}
	var payloadBuf strings.Builder
	payloadBuf.WriteString("payload:\n")
	for j := 0; j < 1800; j++ {
		payloadBuf.WriteString("  - 'very-long-synthetic-domain-entry-for-limit-test-")
		payloadBuf.WriteString(string(rune('a' + (j % 26))))
		payloadBuf.WriteString("-")
		payloadBuf.WriteString(string(rune('0' + ((j / 1000) % 10))))
		payloadBuf.WriteString(string(rune('0' + ((j / 100) % 10))))
		payloadBuf.WriteString(string(rune('0' + ((j / 10) % 10))))
		payloadBuf.WriteString(string(rune('0' + (j % 10))))
		payloadBuf.WriteString(".example.invalid'\n")
	}
	shared := []byte(payloadBuf.String())
	for _, req := range plan.Resources {
		if err := os.WriteFile(filepath.Join(dir, "resources", req.Filename), shared, 0600); err != nil {
			t.Fatal(err)
		}
	}
	compiled, err := CompileResourceConfiguration(source, dir)
	if err != nil {
		t.Fatalf("expected large expanded config to compile, got: %v diag=%s", err, string(LastResourceDiagnosticJSON()))
	}
	if !bytes.Contains(compiled, []byte("velune-staged-rules:")) && len(compiled) <= 4*1024*1024 {
		t.Fatalf("expected either staged rules manifest or compiled config > 4 MiB, got %d bytes", len(compiled))
	}
	frozenPlan, err := PlanResources(compiled)
	if err != nil || len(frozenPlan.Resources) != 0 {
		t.Fatalf("expected compiled 70-provider config to require 0 external resources, got %d err=%v", len(frozenPlan.Resources), err)
	}
}

func TestLargeMRSRuleProviderStagedAsFileWithoutInlineExpansion(t *testing.T) {
	// 构造 3000 条域名（超过 inlineRuleMaxCount=2048）的合成 .mrs 规则集，验证编译后走受控文件直读而非明文展开。
	var text strings.Builder
	for i := 0; i < 3000; i++ {
		text.WriteString("d")
		text.WriteString(string(rune('0' + ((i / 1000) % 10))))
		text.WriteString(string(rune('0' + ((i / 100) % 10))))
		text.WriteString(string(rune('0' + ((i / 10) % 10))))
		text.WriteString(string(rune('0' + (i % 10))))
		text.WriteString(".synthetic.test\n")
	}
	source := []byte("mode: rule\nrule-providers:\n  largeMRS:\n    type: file\n    path: large.mrs\n    behavior: domain\n    format: mrs\nrules:\n  - RULE-SET,largeMRS,DIRECT\n  - MATCH,REJECT\n")
	blob := syntheticMRS(t, "domain", text.String())
	directory := stagedResources(t, source, map[string][]byte{"rule": blob})
	compiled, err := CompileResourceConfiguration(source, directory)
	if err != nil {
		t.Fatalf("expected large .mrs to compile via staged file, got: %v diag=%s", err, string(LastResourceDiagnosticJSON()))
	}
	if !bytes.Contains(compiled, []byte("velune-staged-rules:")) {
		t.Fatal("expected compiled config to contain velune-staged-rules manifest")
	}
	if len(compiled) >= 8*1024 {
		t.Fatalf("expected compact compiled config (< 8 KiB) without inline expansion, got %d bytes", len(compiled))
	}
	frozenPlan, err := PlanResources(compiled)
	if err != nil || len(frozenPlan.Resources) != 0 {
		t.Fatalf("expected frozen staged .mrs config to require 0 external resources, got %d err=%v", len(frozenPlan.Resources), err)
	}
	invBytes, err := DescribeResources(source, compiled)
	if err != nil {
		t.Fatalf("DescribeResources failed for staged .mrs: %v", err)
	}
	if !bytes.Contains(invBytes, []byte(`"preparedPayloadCount":3000`)) {
		t.Fatalf("expected preparedPayloadCount 3000 in inventory, got: %s", string(invBytes))
	}
	rt, err := StartRuntime(compiled, directory, "")
	if err != nil {
		t.Fatalf("expected StartRuntime to load staged .mrs file, got: %v", err)
	}
	_ = rt.Stop()

	// 篡改暂存文件后必须拒绝启动并记录脱敏诊断。
	plan, _ := PlanResources(source)
	targetFile := filepath.Join(directory, "resources", plan.Resources[0].Filename)
	tampered := bytes.Clone(blob)
	tampered[0] ^= 0xff
	if err := os.WriteFile(targetFile, tampered, 0600); err != nil {
		t.Fatal(err)
	}
	if _, err := StartRuntime(compiled, directory, ""); !errors.Is(err, ErrResource) {
		t.Fatalf("expected tampered staged .mrs to fail with ErrResource, got: %v", err)
	}
	if diag := LastResourceDiagnosticJSON(); !bytes.Contains(diag, []byte("largeMRS")) {
		t.Fatalf("expected sanitized diagnostic mentioning largeMRS, got: %s", string(diag))
	}
}
