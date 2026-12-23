package corebridge

import (
	"encoding/json"
	"path/filepath"
	"sort"
	"strconv"
	"strings"

	"github.com/metacubex/mihomo/config"
	"go.yaml.in/yaml/v3"
)

const (
	TargetAppleTunnel   = "apple-tunnel"
	TargetMacLocalProxy = "mac-local-proxy"
	CurrentAdapterVer   = 2
	CurrentCoreVer      = "1.19.34"
)

// AliasConversion 记录等价规则别名转换摘要。
type AliasConversion struct {
	From  string `json:"from"`
	To    string `json:"to"`
	Scope string `json:"scope"`
	Count int    `json:"count"`
}

// SkippedRuleSummary 记录因内核不支持而跳过且已保留原文的规则摘要。
type SkippedRuleSummary struct {
	Scope       string `json:"scope"`
	RuleType    string `json:"ruleType"`
	Count       int    `json:"count"`
	Consequence string `json:"consequence"`
}

// AdaptationReport 脱敏后的双目标配置适配摘要，不包含节点地址、凭据或规则原文。
type AdaptationReport struct {
	SchemaVersion              int                  `json:"schemaVersion"`
	Target                     string               `json:"target"`
	AdapterVersion             int                  `json:"adapterVersion"`
	CoreVersion                string               `json:"coreVersion"`
	DisabledInbounds           bool                 `json:"disabledInbounds"`
	DisabledExternalController bool                 `json:"disabledExternalController"`
	DisabledAllowLan           bool                 `json:"disabledAllowLan"`
	DNSStrategy                string               `json:"dnsStrategy"`
	ConvertedAliases           []AliasConversion    `json:"convertedAliases"`
	SkippedRules               []SkippedRuleSummary `json:"skippedRules"`
	SourceBytes                int                  `json:"sourceBytes"`
	CompiledBytes              int                  `json:"compiledBytes"`
	ResourceCount              int                  `json:"resourceCount"`
	ResourceTotalBytes         int                  `json:"resourceTotalBytes"`
}

func normalizeTarget(target string) string {
	if target == TargetMacLocalProxy {
		return TargetMacLocalProxy
	}
	return TargetAppleTunnel
}

// 第一步只冻结已有 provider；大型 domain/ipcidr 规则集保留受控文件供内核直读，避免膨胀主 YAML。
func inlineProviderDocument(content []byte, directory string) (map[string]any, *config.RawConfig, *stagedRulesManifest, int, int, error) {
	if !filepath.IsAbs(directory) {
		return nil, nil, nil, 0, 0, ErrResource
	}
	plan, err := PlanResources(content)
	if err != nil {
		return nil, nil, nil, 0, 0, err
	}
	var document map[string]any
	if yaml.Unmarshal(content, &document) != nil {
		return nil, nil, nil, 0, 0, ErrConfiguration
	}
	raw, err := readRawConfiguration(content)
	if err != nil {
		return nil, nil, nil, 0, 0, err
	}
	var stagedFiles []stagedRuleAssetManifest
	total, expandedRuleBytes, count := 0, 0, 0
	for _, request := range plan.Resources {
		if request.Kind == "geodata" {
			continue
		}
		mapping := raw.ProxyProvider[request.Name]
		if request.Kind == "rule" {
			mapping = raw.RuleProvider[request.Name]
		}
		format := normalizedStringField(mapping, "format")
		behavior := normalizedStringField(mapping, "behavior")

		// 大型 .mrs 规则集直接流式校验哈希并保留紧凑二进制文件，绝不展开为百万级明文 YAML。
		if request.Kind == "rule" && format == "mrs" && (behavior == "domain" || behavior == "ipcidr") {
			resource, err := readStagedResource(directory, request)
			if err != nil {
				setLastResourceDiagnostic("compile", "rule", request.Name, "ruleFileUnavailable", 0, request.MaximumSize)
				return nil, nil, nil, 0, 0, err
			}
			if len(resource) > MaxResourceTotal-total {
				setLastResourceDiagnostic("compile", "rule", request.Name, "totalResourceSizeExceeded", total+len(resource), MaxResourceTotal)
				return nil, nil, nil, 0, 0, ErrConfigurationLimit
			}
			ruleCount, err := validateMRSAndCount(resource, behavior)
			if err != nil {
				setLastResourceDiagnostic("compile", "rule", request.Name, "invalidMRS", len(resource), request.MaximumSize)
				return nil, nil, nil, 0, 0, err
			}
			total += len(resource)
			count++
			if ruleCount > inlineRuleMaxCount || len(resource) > inlineRuleMaxBytes {
				_, byteCount, shaHex, err := hashStagedGeoFile(directory, request)
				if err != nil {
					setLastResourceDiagnostic("compile", "rule", request.Name, "ruleFileHashFailed", len(resource), request.MaximumSize)
					return nil, nil, nil, 0, 0, err
				}
				for _, key := range []string{"url", "header", "proxy", "interval", "size-limit", "age-secret-key", "path-in-bundle", "payload"} {
					delete(mapping, key)
				}
				mapping["type"] = "file"
				mapping["format"] = "mrs"
				mapping["behavior"] = behavior
				mapping["path"] = "./rules/" + request.Filename
				stagedFiles = append(stagedFiles, stagedRuleAssetManifest{
					Name:      request.Name,
					Filename:  request.Filename,
					Format:    "mrs",
					ByteCount: byteCount,
					SHA256:    shaHex,
					RuleCount: ruleCount,
				})
				continue
			}
			payload, err := mrsResourcePayload(resource, behavior)
			if err != nil {
				setLastResourceDiagnostic("compile", "rule", request.Name, "invalidMRS", len(resource), request.MaximumSize)
				return nil, nil, nil, 0, 0, err
			}
			for _, value := range payload {
				if len(value) > MaxConfigurationSize-expandedRuleBytes {
					setLastResourceDiagnostic("compile", "rule", request.Name, "expandedRuleSizeExceeded", expandedRuleBytes+len(value), MaxConfigurationSize)
					return nil, nil, nil, 0, 0, ErrConfigurationLimit
				}
				expandedRuleBytes += len(value)
			}
			for _, key := range []string{"url", "path", "header", "proxy", "interval", "size-limit", "age-secret-key", "path-in-bundle"} {
				delete(mapping, key)
			}
			mapping["format"] = "yaml"
			mapping["behavior"] = behavior
			mapping["type"], mapping["payload"] = "inline", payload
			continue
		}

		resource, err := readStagedResource(directory, request)
		if err != nil {
			setLastResourceDiagnostic("compile", request.Kind, request.Name, "resourceFileUnavailable", 0, request.MaximumSize)
			return nil, nil, nil, 0, 0, err
		}
		if len(resource) > MaxResourceTotal-total {
			setLastResourceDiagnostic("compile", request.Kind, request.Name, "totalResourceSizeExceeded", total+len(resource), MaxResourceTotal)
			return nil, nil, nil, 0, 0, ErrConfigurationLimit
		}
		total += len(resource)
		count++
		payload, err := resourcePayload(resource, request.Kind, mapping)
		if err != nil {
			setLastResourceDiagnostic("compile", request.Kind, request.Name, "invalidResourcePayload", len(resource), request.MaximumSize)
			return nil, nil, nil, 0, 0, err
		}
		if request.Kind == "rule" {
			values, ok := payload.([]string)
			if !ok {
				setLastResourceDiagnostic("compile", "rule", request.Name, "invalidRulePayloadType", len(resource), request.MaximumSize)
				return nil, nil, nil, 0, 0, ErrResource
			}
			// 大型原生 yaml/text domain/ipcidr 规则集直读受控文件，避免展开成巨型 inline YAML。
			nativeFormat := ""
			if behavior == "domain" || behavior == "ipcidr" {
				if format == "text" {
					nativeFormat = "text"
				} else if (format == "" || format == "yaml" || format == "yml") && isNativeYAMLMappingPayload(resource) {
					nativeFormat = "yaml"
				}
			}
			if nativeFormat != "" && (len(values) > inlineRuleMaxCount || len(resource) > inlineRuleMaxBytes) {
				_, byteCount, shaHex, err := hashStagedGeoFile(directory, request)
				if err != nil {
					setLastResourceDiagnostic("compile", "rule", request.Name, "ruleFileHashFailed", len(resource), request.MaximumSize)
					return nil, nil, nil, 0, 0, err
				}
				for _, key := range []string{"url", "header", "proxy", "interval", "size-limit", "age-secret-key", "path-in-bundle", "payload"} {
					delete(mapping, key)
				}
				mapping["type"] = "file"
				mapping["format"] = nativeFormat
				mapping["behavior"] = behavior
				mapping["path"] = "./rules/" + request.Filename
				stagedFiles = append(stagedFiles, stagedRuleAssetManifest{
					Name:      request.Name,
					Filename:  request.Filename,
					Format:    nativeFormat,
					ByteCount: byteCount,
					SHA256:    shaHex,
					RuleCount: len(values),
				})
				continue
			}
			for _, value := range values {
				if len(value) > MaxConfigurationSize-expandedRuleBytes {
					setLastResourceDiagnostic("compile", "rule", request.Name, "expandedRuleSizeExceeded", expandedRuleBytes+len(value), MaxConfigurationSize)
					return nil, nil, nil, 0, 0, ErrConfigurationLimit
				}
				expandedRuleBytes += len(value)
			}
		}
		for _, key := range []string{"url", "path", "header", "proxy", "interval", "size-limit", "age-secret-key", "path-in-bundle"} {
			delete(mapping, key)
		}
		if request.Kind == "rule" {
			if format == "mrs" || format == "yml" {
				mapping["format"] = "yaml"
			} else if format != "" {
				mapping["format"] = format
			}
			if behavior != "" {
				mapping["behavior"] = behavior
			}
		}
		mapping["type"], mapping["payload"] = "inline", payload
	}
	var stagedManifest *stagedRulesManifest
	if len(stagedFiles) > 0 {
		stagedManifest = &stagedRulesManifest{SchemaVersion: 1, Files: stagedFiles}
		document[stagedRulesManifestKey] = stagedManifest
	}
	if raw.ProxyProvider != nil {
		document["proxy-providers"] = raw.ProxyProvider
	}
	if raw.RuleProvider != nil {
		document["rule-providers"] = raw.RuleProvider
	}
	return document, raw, stagedManifest, total, count, nil
}

// 兼容其他客户端的端口别名，跳过当前内核无法匹配的 URL-REGEX 并写入结构化报告。
// 整组跳过后为空或顶层规则清空均明确拒绝，禁止静默降级为直连。
func adaptForTarget(document map[string]any, raw *config.RawConfig, target string) (*AdaptationReport, int, error) {
	resolved := normalizeTarget(target)
	report := &AdaptationReport{
		SchemaVersion:              1,
		Target:                     resolved,
		AdapterVersion:             CurrentAdapterVer,
		CoreVersion:                CurrentCoreVer,
		DisabledInbounds:           raw.Port != 0 || raw.MixedPort != 0 || raw.SocksPort != 0 || raw.RedirPort != 0 || raw.TProxyPort != 0,
		DisabledExternalController: raw.ExternalController != "" || raw.ExternalControllerTLS != "" || raw.ExternalControllerUnix != "" || raw.ExternalControllerPipe != "",
		DisabledAllowLan:           raw.AllowLan,
		ConvertedAliases:           []AliasConversion{},
		SkippedRules:               []SkippedRuleSummary{},
	}
	if resolved == TargetAppleTunnel {
		dns, _ := document["dns"].(map[string]any)
		if dns == nil {
			dns = make(map[string]any)
		}
		dns["enable"] = true
		if !hasNonEmptyNameserver(dns["nameserver"]) {
			dns["nameserver"] = config.DefaultRawConfig().DNS.NameServer
			report.DNSStrategy = "tunnel-default-nameserver"
		} else {
			report.DNSStrategy = "tunnel-source-nameserver"
		}
		document["dns"] = dns
	} else {
		// Mac 系统代理模式下不强行覆写隧道 DNS 语义；仅关闭外部 DNS 监听。
		if dns, ok := document["dns"].(map[string]any); ok && dns != nil {
			delete(dns, "listen")
			document["dns"] = dns
			report.DNSStrategy = "local-proxy-preserve-source"
		} else {
			report.DNSStrategy = "local-proxy-system-resolver"
		}
	}

	totalSkipped := 0

	// 1. 适配顶层 rules（支持 DEST-PORT 别名转换与 URL-REGEX 跳过）。
	if rawRules, exists := document["rules"]; exists {
		var topValues []string
		switch slice := rawRules.(type) {
		case []string:
			topValues = slice
		case []any:
			for _, item := range slice {
				text, ok := item.(string)
				if !ok {
					return nil, 0, ErrResource
				}
				topValues = append(topValues, text)
			}
		}
		if len(topValues) > 0 {
			kept, converted, skipped, err := adaptRuleList(topValues)
			if err != nil {
				return nil, 0, err
			}
			if len(kept) == 0 {
				return nil, 0, ErrResource
			}
			if converted > 0 {
				report.ConvertedAliases = append(report.ConvertedAliases, AliasConversion{
					From: "DEST-PORT", To: "DST-PORT", Scope: "rules", Count: converted,
				})
			}
			if skipped > 0 {
				report.SkippedRules = append(report.SkippedRules, SkippedRuleSummary{
					Scope: "rules", RuleType: "URL-REGEX", Count: skipped,
					Consequence: "相关请求将跳过这些条目并继续匹配后续规则。",
				})
				totalSkipped += skipped
			}
			document["rules"] = kept
		}
	}

	// 2. 适配 classical rule-providers（按名称排序保证报告输出确定性）。
	providerNames := make([]string, 0, len(raw.RuleProvider))
	for name := range raw.RuleProvider {
		providerNames = append(providerNames, name)
	}
	sort.Strings(providerNames)
	for _, name := range providerNames {
		provider := raw.RuleProvider[name]
		if normalizedStringField(provider, "behavior") != "classical" {
			continue
		}
		var values []string
		switch payload := provider["payload"].(type) {
		case []string:
			values = payload
		case []any:
			for _, item := range payload {
				value, ok := item.(string)
				if !ok {
					return nil, 0, ErrResource
				}
				values = append(values, value)
			}
		default:
			return nil, 0, ErrResource
		}
		// 显式空占位规则集原样保留；非空列表被跳过成空集时仍拒绝，避免静默降级。
		if len(values) == 0 {
			provider["payload"] = []string{}
			continue
		}
		kept, converted, skipped, err := adaptRuleList(values)
		if err != nil {
			return nil, 0, err
		}
		if len(kept) == 0 {
			return nil, 0, ErrResource
		}
		if converted > 0 {
			report.ConvertedAliases = append(report.ConvertedAliases, AliasConversion{
				From: "DEST-PORT", To: "DST-PORT", Scope: "rule-provider:" + name, Count: converted,
			})
		}
		if skipped > 0 {
			report.SkippedRules = append(report.SkippedRules, SkippedRuleSummary{
				Scope: "rule-provider:" + name, RuleType: "URL-REGEX", Count: skipped,
				Consequence: "相关请求将跳过这些条目并继续匹配后续规则。",
			})
			totalSkipped += skipped
		}
		provider["payload"] = kept
	}
	return report, totalSkipped, nil
}

func hasNonEmptyNameserver(value any) bool {
	switch list := value.(type) {
	case []string:
		return len(list) > 0
	case []any:
		return len(list) > 0
	default:
		return false
	}
}

func adaptRuleList(values []string) ([]string, int, int, error) {
	kept := make([]string, 0, len(values))
	converted := 0
	skipped := 0
	for _, value := range values {
		kind, rest, _ := strings.Cut(value, ",")
		switch kind {
		case "DEST-PORT":
			value = "DST-PORT," + rest
			converted++
		case "URL-REGEX":
			if strings.TrimSpace(rest) == "" {
				return nil, 0, 0, ErrResource
			}
			skipped++
			continue
		}
		kept = append(kept, value)
	}
	return kept, converted, skipped, nil
}

func marshalResourceDocument(document map[string]any) ([]byte, error) {
	content, err := yaml.Marshal(document)
	if err != nil || len(content) > MaxConfigurationSize {
		setLastResourceDiagnostic("compile", "config", "", "compiledYAMLSizeExceeded", len(content), MaxConfigurationSize)
		return nil, ErrConfigurationLimit
	}
	return content, nil
}

// 不解析内核或下载；只根据已取得的 provider 字节返回完整 Geo 依赖。
func PlanResourcesWithInputs(content []byte, directory string) (ResourcePlan, error) {
	clearLastResourceDiagnostic()
	plan := ResourcePlan{SchemaVersion: 1, Resources: []ResourceRequest{}}
	document, raw, _, _, _, err := inlineProviderDocument(content, directory)
	if err != nil {
		return plan, err
	}
	frozen, err := marshalResourceDocument(document)
	if err != nil {
		return plan, err
	}
	plan.Resources, err = geoResourceRequests(frozen, raw)
	if err != nil {
		return plan, err
	}
	if len(raw.ProxyProvider)+len(raw.RuleProvider)+len(plan.Resources) > MaxResourceCount {
		setLastResourceDiagnostic("plan", "geodata", "", "resourceCountExceeded", len(raw.ProxyProvider)+len(raw.RuleProvider)+len(plan.Resources), MaxResourceCount)
		return plan, ErrConfigurationLimit
	}
	return plan, nil
}

// CompileResourceConfiguration 保持旧签名兼容，默认按 apple-tunnel 目标编译。
func CompileResourceConfiguration(content []byte, directory string) ([]byte, error) {
	compiled, _, err := CompileResourceConfigurationForTarget(content, directory, TargetAppleTunnel)
	return compiled, err
}

// CompileResourceConfigurationForTarget 按目标平台生成运行配置与脱敏适配报告。
func CompileResourceConfigurationForTarget(content []byte, directory, target string) ([]byte, []byte, error) {
	clearLastResourceDiagnostic()
	document, raw, _, total, resourceCount, err := inlineProviderDocument(content, directory)
	if err != nil {
		return nil, nil, err
	}
	frozen, err := marshalResourceDocument(document)
	if err != nil {
		return nil, nil, err
	}
	requests, err := geoResourceRequests(frozen, raw)
	if err != nil {
		return nil, nil, err
	}
	if len(raw.ProxyProvider)+len(raw.RuleProvider)+len(requests) > MaxResourceCount {
		return nil, nil, ErrConfigurationLimit
	}
	marker, err := bindGeoAssets(content, requests, directory, total)
	if err != nil {
		return nil, nil, err
	}
	if marker != nil {
		document[geoManifestKey] = marker
		document["geo-auto-update"] = false
		document["geodata-loader"] = "memconservative"
		document["geox-url"] = map[string]string{"geoip": "", "geosite": "", "mmdb": "", "asn": ""}
		resourceCount += len(marker.Files)
		for _, f := range marker.Files {
			total += f.ByteCount
		}
	}
	report, skipped, err := adaptForTarget(document, raw, target)
	if err != nil {
		return nil, nil, err
	}
	compiled, err := marshalResourceDocument(document)
	if err != nil {
		return nil, nil, err
	}
	if skipped > 0 {
		compiled = append([]byte("# velune-skipped-url-regex: "+strconv.Itoa(skipped)+"\n"), compiled...)
		if len(compiled) > MaxConfigurationSize {
			return nil, nil, ErrConfigurationLimit
		}
	}
	if _, err := ValidateConfiguration(compiled, directory); err != nil {
		return nil, nil, err
	}
	report.SourceBytes = len(content)
	report.CompiledBytes = len(compiled)
	report.ResourceCount = resourceCount
	report.ResourceTotalBytes = total
	reportJSON, err := json.Marshal(report)
	if err != nil {
		return nil, nil, ErrConfiguration
	}
	return compiled, reportJSON, nil
}
