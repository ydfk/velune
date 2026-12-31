package corebridge

import (
	"bytes"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"net/netip"
	"os"
	"path/filepath"
	"sort"
	"strconv"
	"strings"

	"github.com/metacubex/mihomo/config"
	P "github.com/metacubex/mihomo/constant/provider"
	ruleprovider "github.com/metacubex/mihomo/rules/provider"
	"go.yaml.in/yaml/v3"
)

const (
	TargetAppleTunnel   = "apple-tunnel"
	TargetMacLocalProxy = "mac-local-proxy"
	CurrentAdapterVer   = 6
	CurrentCoreVer      = "1.19.34"
)

// CoreCompileOptions 控制编译期核心参数覆写，语义与 Swift 侧 CoreSettings 严格对齐。
type CoreCompileOptions struct {
	LogLevel                   string   `json:"logLevel"`
	IPv6                       string   `json:"ipv6"`
	UnifiedDelay               string   `json:"unifiedDelay"`
	TCPConcurrent              string   `json:"tcpConcurrent"`
	KeepAliveIntervalSeconds   int      `json:"keepAliveIntervalSeconds"`
	KeepAliveIdleSeconds       int      `json:"keepAliveIdleSeconds"`
	GlobalClientFingerprint    string   `json:"globalClientFingerprint"`
	FindProcessMode            string   `json:"findProcessMode"`
	GeodataMode                string   `json:"geodataMode"`
	GeodataLoader              string   `json:"geodataLoader"`
	DNSOverrideEnabled         bool     `json:"dnsOverrideEnabled"`
	DNSEnhancedMode            string   `json:"dnsEnhancedMode"`
	FakeIPRange                string   `json:"fakeIPRange"`
	DNSUseHosts                string   `json:"dnsUseHosts"`
	DNSUseSystemHosts          string   `json:"dnsUseSystemHosts"`
	DNSRespectRules            string   `json:"dnsRespectRules"`
	DNSPreferH3                string   `json:"dnsPreferH3"`
	DNSCacheAlgorithm          string   `json:"dnsCacheAlgorithm"`
	OverrideNameservers        bool     `json:"overrideNameservers"`
	DefaultNameservers         []string `json:"defaultNameservers"`
	Nameservers                []string `json:"nameservers"`
	FallbackNameservers        []string `json:"fallbackNameservers"`
	CustomFakeIPFilter         []string `json:"customFakeIPFilter"`
	Sniffer                    string   `json:"sniffer"`
	SnifferForceDNSMapping     string   `json:"snifferForceDNSMapping"`
	SnifferParsePureIP         string   `json:"snifferParsePureIP"`
	SnifferOverrideDestination string   `json:"snifferOverrideDestination"`
	SnifferHTTP                bool     `json:"snifferHTTP"`
	SnifferTLS                 bool     `json:"snifferTLS"`
	SnifferQUIC                bool     `json:"snifferQUIC"`
}

// DefaultCoreCompileOptions 返回与 Swift 侧 CoreSettings.default 一致的默认覆写策略。
func DefaultCoreCompileOptions() CoreCompileOptions {
	return CoreCompileOptions{
		LogLevel:                   "warning",
		IPv6:                       "disabled",
		UnifiedDelay:               "enabled",
		TCPConcurrent:              "enabled",
		KeepAliveIntervalSeconds:   30,
		KeepAliveIdleSeconds:       600,
		GlobalClientFingerprint:    "chrome",
		FindProcessMode:            "off",
		GeodataMode:                "follow",
		GeodataLoader:              "memconservative",
		DNSOverrideEnabled:         true,
		DNSEnhancedMode:            "fakeIP",
		FakeIPRange:                "198.18.0.1/16",
		DNSUseHosts:                "enabled",
		DNSUseSystemHosts:          "enabled",
		DNSRespectRules:            "disabled",
		DNSPreferH3:                "disabled",
		DNSCacheAlgorithm:          "arc",
		OverrideNameservers:        false,
		DefaultNameservers:         []string{"223.5.5.5", "119.29.29.29"},
		Nameservers:                []string{"https://doh.pub/dns-query", "https://dns.alidns.com/dns-query", "223.5.5.5", "119.29.29.29"},
		FallbackNameservers:        []string{},
		CustomFakeIPFilter:         []string{},
		Sniffer:                    "enabled",
		SnifferForceDNSMapping:     "enabled",
		SnifferParsePureIP:         "enabled",
		SnifferOverrideDestination: "disabled",
		SnifferHTTP:                true,
		SnifferTLS:                 true,
		SnifferQUIC:                true,
	}
}

// NoOverrideCoreCompileOptions 仅用于底层 Go 编译 API 未传 optionsJSON 时，保留源配置显式声明。
func NoOverrideCoreCompileOptions() CoreCompileOptions {
	return CoreCompileOptions{
		LogLevel:                   "follow",
		IPv6:                       "follow",
		UnifiedDelay:               "follow",
		TCPConcurrent:              "follow",
		KeepAliveIntervalSeconds:   0,
		KeepAliveIdleSeconds:       0,
		GlobalClientFingerprint:    "follow",
		FindProcessMode:            "follow",
		GeodataMode:                "follow",
		GeodataLoader:              "follow",
		DNSOverrideEnabled:         false,
		DNSEnhancedMode:            "autoFakeIP",
		FakeIPRange:                "198.18.0.1/16",
		DNSUseHosts:                "follow",
		DNSUseSystemHosts:          "follow",
		DNSRespectRules:            "follow",
		DNSPreferH3:                "follow",
		DNSCacheAlgorithm:          "follow",
		OverrideNameservers:        false,
		Sniffer:                    "follow",
		SnifferForceDNSMapping:     "follow",
		SnifferParsePureIP:         "follow",
		SnifferOverrideDestination: "follow",
		SnifferHTTP:                true,
		SnifferTLS:                 true,
		SnifferQUIC:                true,
	}
}

func normalizeToggle(value, fallback string) string {
	switch value {
	case "follow", "enabled", "disabled":
		return value
	default:
		return fallback
	}
}

func normalizeEnum(value, fallback string, allowed ...string) string {
	for _, candidate := range allowed {
		if value == candidate {
			return value
		}
	}
	return fallback
}

func normalizeStringSlice(items []string) []string {
	seen := make(map[string]bool, len(items))
	result := make([]string, 0, len(items))
	for _, raw := range items {
		trimmed := strings.TrimSpace(raw)
		if trimmed == "" || seen[trimmed] {
			continue
		}
		seen[trimmed] = true
		result = append(result, trimmed)
	}
	return result
}

func normalizeFakeIPRange(raw string) string {
	trimmed := strings.TrimSpace(raw)
	if prefix, err := netip.ParsePrefix(trimmed); err == nil && prefix.Addr().Is4() {
		return prefix.String()
	}
	return "198.18.0.1/16"
}

func ParseCoreCompileOptions(raw []byte) (CoreCompileOptions, error) {
	if len(bytes.TrimSpace(raw)) == 0 {
		return NoOverrideCoreCompileOptions(), nil
	}
	defaults := DefaultCoreCompileOptions()
	parsed := defaults
	if err := json.Unmarshal(raw, &parsed); err != nil {
		return defaults, ErrConfiguration
	}
	parsed.LogLevel = normalizeEnum(parsed.LogLevel, defaults.LogLevel, "warning", "error", "info", "debug", "silent", "follow")
	parsed.IPv6 = normalizeToggle(parsed.IPv6, defaults.IPv6)
	parsed.UnifiedDelay = normalizeToggle(parsed.UnifiedDelay, defaults.UnifiedDelay)
	parsed.TCPConcurrent = normalizeToggle(parsed.TCPConcurrent, defaults.TCPConcurrent)
	if parsed.KeepAliveIntervalSeconds <= 0 {
		parsed.KeepAliveIntervalSeconds = 0
	} else if parsed.KeepAliveIntervalSeconds < 5 {
		parsed.KeepAliveIntervalSeconds = 5
	} else if parsed.KeepAliveIntervalSeconds > 600 {
		parsed.KeepAliveIntervalSeconds = 600
	}
	if parsed.KeepAliveIdleSeconds <= 0 {
		parsed.KeepAliveIdleSeconds = 0
	} else if parsed.KeepAliveIdleSeconds < 15 {
		parsed.KeepAliveIdleSeconds = 15
	} else if parsed.KeepAliveIdleSeconds > 3600 {
		parsed.KeepAliveIdleSeconds = 3600
	}
	parsed.GlobalClientFingerprint = normalizeEnum(parsed.GlobalClientFingerprint, defaults.GlobalClientFingerprint, "chrome", "safari", "firefox", "ios", "edge", "random", "none", "follow")
	parsed.FindProcessMode = normalizeEnum(parsed.FindProcessMode, defaults.FindProcessMode, "off", "strict", "always", "follow")
	parsed.GeodataMode = normalizeEnum(parsed.GeodataMode, defaults.GeodataMode, "follow", "mmdb", "dat")
	parsed.GeodataLoader = normalizeEnum(parsed.GeodataLoader, defaults.GeodataLoader, "memconservative", "standard", "follow")
	parsed.DNSEnhancedMode = normalizeEnum(parsed.DNSEnhancedMode, defaults.DNSEnhancedMode, "autoFakeIP", "fakeIP", "redirHost", "follow")
	parsed.FakeIPRange = normalizeFakeIPRange(parsed.FakeIPRange)
	parsed.DNSUseHosts = normalizeToggle(parsed.DNSUseHosts, defaults.DNSUseHosts)
	parsed.DNSUseSystemHosts = normalizeToggle(parsed.DNSUseSystemHosts, defaults.DNSUseSystemHosts)
	parsed.DNSRespectRules = normalizeToggle(parsed.DNSRespectRules, defaults.DNSRespectRules)
	parsed.DNSPreferH3 = normalizeToggle(parsed.DNSPreferH3, defaults.DNSPreferH3)
	parsed.DNSCacheAlgorithm = normalizeEnum(parsed.DNSCacheAlgorithm, defaults.DNSCacheAlgorithm, "arc", "lru", "follow")
	parsed.DefaultNameservers = normalizeStringSlice(parsed.DefaultNameservers)
	parsed.Nameservers = normalizeStringSlice(parsed.Nameservers)
	parsed.FallbackNameservers = normalizeStringSlice(parsed.FallbackNameservers)
	parsed.CustomFakeIPFilter = normalizeStringSlice(parsed.CustomFakeIPFilter)
	parsed.Sniffer = normalizeToggle(parsed.Sniffer, defaults.Sniffer)
	parsed.SnifferForceDNSMapping = normalizeToggle(parsed.SnifferForceDNSMapping, defaults.SnifferForceDNSMapping)
	parsed.SnifferParsePureIP = normalizeToggle(parsed.SnifferParsePureIP, defaults.SnifferParsePureIP)
	parsed.SnifferOverrideDestination = normalizeToggle(parsed.SnifferOverrideDestination, defaults.SnifferOverrideDestination)
	return parsed, nil
}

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

// compileRulesToStagedMRS 在宿主编译期将大型 domain/ipcidr 文本或 YAML 规则列表转换为紧凑 .mrs 二进制并原子落盘，
// 避免 50 MiB iOS 隧道扩展每次启动逐行解析数兆明文 YAML。
func compileRulesToStagedMRS(values []string, behavior, directory, filename string) (int, int, string, error) {
	var ruleBehavior P.RuleBehavior
	switch behavior {
	case "domain":
		ruleBehavior = P.Domain
	case "ipcidr":
		ruleBehavior = P.IPCIDR
	default:
		return 0, 0, "", ErrResourceUnsupported
	}
	var mrsBuf bytes.Buffer
	if err := ruleprovider.ConvertToMrs([]byte(strings.Join(values, "\n")), ruleBehavior, P.TextRule, &mrsBuf); err != nil {
		return 0, 0, "", ErrResource
	}
	mrsBytes := mrsBuf.Bytes()
	if len(mrsBytes) < 1 || len(mrsBytes) > MaxResourceSize {
		return 0, 0, "", ErrConfigurationLimit
	}
	ruleCount, err := validateMRSAndCount(mrsBytes, behavior)
	if err != nil {
		return 0, 0, "", err
	}
	resourceDir := filepath.Join(directory, "resources")
	tmpFile, err := os.CreateTemp(resourceDir, ".mrs-compile-*")
	if err != nil {
		return 0, 0, "", ErrResource
	}
	tmpPath := tmpFile.Name()
	committed := false
	defer func() {
		if !committed {
			_ = tmpFile.Close()
			_ = os.Remove(tmpPath)
		}
	}()
	if _, err := tmpFile.Write(mrsBytes); err != nil {
		return 0, 0, "", ErrResource
	}
	if err := tmpFile.Close(); err != nil {
		return 0, 0, "", ErrResource
	}
	if err := os.Chmod(tmpPath, 0600); err != nil {
		return 0, 0, "", ErrResource
	}
	if err := os.Rename(tmpPath, filepath.Join(resourceDir, filename)); err != nil {
		return 0, 0, "", ErrResource
	}
	committed = true
	sum := sha256.Sum256(mrsBytes)
	return len(mrsBytes), ruleCount, hex.EncodeToString(sum[:]), nil
}

// 第一步只冻结已有 provider；大型 domain/ipcidr 规则集在编译期统一转换为受控 .mrs 文件直读，避免膨胀主 YAML 与扩展内存。
func inlineProviderDocument(content []byte, directory string, precompileMRS bool) (map[string]any, *config.RawConfig, *stagedRulesManifest, int, int, error) {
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
			// 大型 yaml/text domain/ipcidr 规则集在编译期统一预编译为紧凑 .mrs 受控文件，消除扩展端十万次级 YAML 解码。
			if (behavior == "domain" || behavior == "ipcidr") && (len(values) > inlineRuleMaxCount || len(resource) > inlineRuleMaxBytes) {
				if precompileMRS {
					byteCount, ruleCount, shaHex, err := compileRulesToStagedMRS(values, behavior, directory, request.Filename)
					if err != nil {
						setLastResourceDiagnostic("compile", "rule", request.Name, "mrsPrecompileFailed", len(resource), request.MaximumSize)
						return nil, nil, nil, 0, 0, err
					}
					total = total - len(resource) + byteCount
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
				nativeFormat := ""
				if format == "text" {
					nativeFormat = "text"
				} else if (format == "" || format == "yaml" || format == "yml") && isNativeYAMLMappingPayload(resource) {
					nativeFormat = "yaml"
				}
				if nativeFormat != "" {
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

// 兼容其他客户端的端口别名，跳过当前内核无法匹配的 URL-REGEX 并写入结构化报告，同时应用核心设置覆写。
// 整组跳过后为空或顶层规则清空均明确拒绝，禁止静默降级为直连。
func adaptForTarget(document map[string]any, raw *config.RawConfig, target string, opts CoreCompileOptions) (*AdaptationReport, int, error) {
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

	// 双目标通用核心覆写：日志等级、Unified Delay、TCP 并发握手、保活间隔与空闲、TLS 指纹、进程匹配模式。
	if opts.LogLevel != "follow" && opts.LogLevel != "" {
		document["log-level"] = opts.LogLevel
	}
	switch opts.UnifiedDelay {
	case "enabled":
		document["unified-delay"] = true
	case "disabled":
		document["unified-delay"] = false
	}
	switch opts.TCPConcurrent {
	case "enabled":
		document["tcp-concurrent"] = true
	case "disabled":
		document["tcp-concurrent"] = false
	}
	if opts.KeepAliveIntervalSeconds > 0 {
		document["keep-alive-interval"] = opts.KeepAliveIntervalSeconds
		document["disable-keep-alive"] = false
	}
	if opts.KeepAliveIdleSeconds > 0 {
		document["keep-alive-idle"] = opts.KeepAliveIdleSeconds
	}
	switch opts.GlobalClientFingerprint {
	case "none":
		delete(document, "global-client-fingerprint")
	case "follow", "":
	default:
		document["global-client-fingerprint"] = opts.GlobalClientFingerprint
	}
	if opts.FindProcessMode != "follow" && opts.FindProcessMode != "" {
		document["find-process-mode"] = opts.FindProcessMode
	}
	switch opts.GeodataLoader {
	case "standard":
		document["geodata-loader"] = "standard"
	case "memconservative":
		document["geodata-loader"] = "memconservative"
	case "follow", "":
		if resolved == TargetAppleTunnel && document[geoManifestKey] != nil {
			document["geodata-loader"] = "memconservative"
		}
	}

	if resolved == TargetAppleTunnel {
		dns, _ := document["dns"].(map[string]any)
		if dns == nil {
			dns = make(map[string]any)
		}
		dns["enable"] = true
		hasSourceNS := hasNonEmptyNameserver(dns["nameserver"])
		if !hasSourceNS {
			dns["nameserver"] = config.DefaultRawConfig().DNS.NameServer
			report.DNSStrategy = "tunnel-default-nameserver"
		} else {
			report.DNSStrategy = "tunnel-source-nameserver"
		}
		applyDNSOverrides(document, dns, opts)
		// 非自定义且未关闭 DNS 覆写时，为纯 DoH/DoT/DoQ 补齐无状态 UDP IP 兜底，避免上游 HTTP/2 连接僵死后 5s ServFail 被系统负缓存。
		if opts.DNSOverrideEnabled && !opts.OverrideNameservers {
			udpFallback := []string{"223.5.5.5", "119.29.29.29"}
			if hasNonEmptyNameserver(dns["nameserver"]) && !nameserversHavePlainFallback(dns["nameserver"]) {
				dns["nameserver"] = mergeUniqueStrings(dns["nameserver"], udpFallback)
			}
			if hasNonEmptyNameserver(dns["default-nameserver"]) && !nameserversHavePlainFallback(dns["default-nameserver"]) {
				dns["default-nameserver"] = mergeUniqueStrings(dns["default-nameserver"], udpFallback)
			}
		}
		// 仅当源配置未显式声明引导 DNS 且 nameserver 含域名型加密 DNS 时补齐。
		if !hasNonEmptyNameserver(dns["default-nameserver"]) && nameserversContainDomainHost(dns["nameserver"]) {
			dns["default-nameserver"] = []string{"223.5.5.5", "119.29.29.29"}
		}
		document["dns"] = dns
		// 应用核心设置中的域名嗅探开关（默认启用且 override-destination: false，保护国内 HTTPDNS CDN 目标 IP）。
		applySnifferOverride(document, opts, true)
	} else {
		// Mac 系统代理模式下关闭外部 DNS 监听；仅在源配置声明 dns 或用户显式开启上游覆盖时写入 dns 段。
		dns, hasDNS := document["dns"].(map[string]any)
		if hasDNS && dns != nil {
			delete(dns, "listen")
			applyDNSOverrides(document, dns, opts)
			document["dns"] = dns
			report.DNSStrategy = "local-proxy-preserve-source"
		} else if opts.OverrideNameservers && (len(opts.Nameservers) > 0 || len(opts.DefaultNameservers) > 0 || len(opts.FallbackNameservers) > 0) {
			dns = map[string]any{"enable": true}
			applyDNSOverrides(document, dns, opts)
			document["dns"] = dns
			report.DNSStrategy = "local-proxy-custom-dns"
		} else {
			switch opts.IPv6 {
			case "disabled":
				document["ipv6"] = false
			case "enabled":
				document["ipv6"] = true
			}
			report.DNSStrategy = "local-proxy-system-resolver"
		}
		// Mac 系统代理模式下当用户显式启用嗅探时注入默认 sniffer；跟随配置时不强加。
		applySnifferOverride(document, opts, opts.Sniffer == "enabled")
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

func asString(value any) string {
	text, _ := value.(string)
	return text
}

func nameserversContainDomainHost(value any) bool {
	var items []string
	switch list := value.(type) {
	case []string:
		items = list
	case []any:
		for _, item := range list {
			if text, ok := item.(string); ok {
				items = append(items, text)
			}
		}
	}
	for _, entry := range items {
		lower := strings.ToLower(strings.TrimSpace(entry))
		if strings.HasPrefix(lower, "https://") || strings.HasPrefix(lower, "tls://") ||
			strings.HasPrefix(lower, "quic://") || strings.HasPrefix(lower, "h3://") {
			return true
		}
	}
	return false
}

// isPlainStatelessNameserver 判断条目是否为无需持久 TLS/HTTP2 连接的无状态解析器（IP UDP、system 或 dhcp）。
func isPlainStatelessNameserver(entry string) bool {
	trimmed := strings.TrimSpace(entry)
	if trimmed == "" {
		return false
	}
	lower := strings.ToLower(trimmed)
	if lower == "system" || strings.HasPrefix(lower, "dhcp://") {
		return true
	}
	// 排除所有加密或 TCP 持久连接协议前缀。
	for _, prefix := range []string{"https://", "tls://", "quic://", "h3://", "tcp://", "rcode://"} {
		if strings.HasPrefix(lower, prefix) {
			return false
		}
	}
	host := trimmed
	if strings.HasPrefix(lower, "udp://") {
		host = trimmed[len("udp://"):]
	}
	if idx := strings.IndexByte(host, '#'); idx >= 0 {
		host = host[:idx]
	}
	host = strings.TrimSpace(host)
	if host == "" {
		return false
	}
	if addrPort, err := netip.ParseAddrPort(host); err == nil {
		return addrPort.Addr().IsValid()
	}
	host = strings.TrimPrefix(strings.TrimSuffix(host, "]"), "[")
	_, err := netip.ParseAddr(host)
	return err == nil
}

func nameserversHavePlainFallback(value any) bool {
	switch list := value.(type) {
	case []string:
		for _, entry := range list {
			if isPlainStatelessNameserver(entry) {
				return true
			}
		}
	case []any:
		for _, item := range list {
			if text, ok := item.(string); ok && isPlainStatelessNameserver(text) {
				return true
			}
		}
	}
	return false
}

func defaultFakeIPFilter() []string {
	return []string{
		"*.lan",
		"*.local",
		"+.arpa",
		"time.*.com",
		"ntp.*.com",
		"+.msftconnecttest.com",
		"+.msftncsi.com",
		"localhost.ptlogin2.qq.com",
		"+.stun.*.*",
		"+.stun.*.*.*",
		"+.stun.*.*.*.*",
		"mesu.apple.com",
		"swscan.apple.com",
		"swquery.apple.com",
		"swdownload.apple.com",
		"swcdn.apple.com",
		"swdist.apple.com",
		"lens.l.google.com",
		"stun.l.google.com",
		"+.push.apple.com",
	}
}

func applyToggle(target map[string]any, key, value string) {
	switch value {
	case "enabled":
		target[key] = true
	case "disabled":
		target[key] = false
	}
}

func mergeUniqueStrings(existing any, extras []string) []string {
	var base []string
	switch list := existing.(type) {
	case []string:
		base = append(base, list...)
	case []any:
		for _, item := range list {
			if text, ok := item.(string); ok {
				base = append(base, text)
			}
		}
	}
	return normalizeStringSlice(append(base, extras...))
}

func applyDNSOverrides(document, dns map[string]any, opts CoreCompileOptions) {
	// 应用核心设置中的 IPv6 总开关（默认禁用，彻底避免无 IPv6 出口下的 no route to host）。
	switch opts.IPv6 {
	case "disabled":
		document["ipv6"] = false
		dns["ipv6"] = false
		delete(dns, "fake-ip-range6")
	case "enabled":
		document["ipv6"] = true
		dns["ipv6"] = true
	}

	if opts.DNSEnhancedMode == "autoFakeIP" {
		if strings.TrimSpace(asString(dns["enhanced-mode"])) == "" {
			dns["enhanced-mode"] = "fake-ip"
		}
	}

	if opts.DNSOverrideEnabled {
		switch opts.DNSEnhancedMode {
		case "fakeIP":
			dns["enhanced-mode"] = "fake-ip"
		case "redirHost":
			dns["enhanced-mode"] = "redir-host"
		}
		applyToggle(dns, "use-hosts", opts.DNSUseHosts)
		applyToggle(dns, "use-system-hosts", opts.DNSUseSystemHosts)
		applyToggle(dns, "respect-rules", opts.DNSRespectRules)
		applyToggle(dns, "prefer-h3", opts.DNSPreferH3)
		if opts.DNSCacheAlgorithm == "arc" || opts.DNSCacheAlgorithm == "lru" {
			dns["cache-algorithm"] = opts.DNSCacheAlgorithm
		}
		if opts.OverrideNameservers {
			if len(opts.DefaultNameservers) > 0 {
				dns["default-nameserver"] = opts.DefaultNameservers
			}
			if len(opts.Nameservers) > 0 {
				dns["nameserver"] = opts.Nameservers
			}
			if len(opts.FallbackNameservers) > 0 {
				dns["fallback"] = opts.FallbackNameservers
				// 覆写阶段若源配置未声明 fallback-filter，关闭默认 geoip 过滤器以避免在未绑定 Country.mmdb 时触发校验失败。
				if dns["fallback-filter"] == nil {
					dns["fallback-filter"] = map[string]any{"geoip": false}
				}
			}
		}
		// 开启 respect-rules 时，Mihomo 强制要求存在 proxy-server-nameserver。
		if enabled, _ := dns["respect-rules"].(bool); enabled && !hasNonEmptyNameserver(dns["proxy-server-nameserver"]) {
			if hasNonEmptyNameserver(dns["default-nameserver"]) {
				dns["proxy-server-nameserver"] = dns["default-nameserver"]
			} else {
				dns["proxy-server-nameserver"] = []string{"223.5.5.5", "119.29.29.29"}
			}
		}
	}

	if strings.EqualFold(strings.TrimSpace(asString(dns["enhanced-mode"])), "fake-ip") {
		if opts.DNSOverrideEnabled && strings.TrimSpace(opts.FakeIPRange) != "" {
			dns["fake-ip-range"] = normalizeFakeIPRange(opts.FakeIPRange)
		} else if strings.TrimSpace(asString(dns["fake-ip-range"])) == "" {
			dns["fake-ip-range"] = "198.18.0.1/16"
		}
		if !hasNonEmptyNameserver(dns["fake-ip-filter"]) {
			dns["fake-ip-filter"] = defaultFakeIPFilter()
		}
		if opts.DNSOverrideEnabled && len(opts.CustomFakeIPFilter) > 0 {
			dns["fake-ip-filter"] = mergeUniqueStrings(dns["fake-ip-filter"], opts.CustomFakeIPFilter)
		}
	}
}

func applySnifferOverride(document map[string]any, opts CoreCompileOptions, injectDefaultWhenMissing bool) {
	switch opts.Sniffer {
	case "enabled":
		existing, ok := document["sniffer"].(map[string]any)
		if !ok || existing == nil {
			if !injectDefaultWhenMissing {
				return
			}
			existing = defaultTunnelSniffer()
		} else {
			existing["enable"] = true
		}
		applyToggle(existing, "force-dns-mapping", opts.SnifferForceDNSMapping)
		applyToggle(existing, "parse-pure-ip", opts.SnifferParsePureIP)
		applyToggle(existing, "override-destination", opts.SnifferOverrideDestination)
		if injectDefaultWhenMissing || existing["sniff"] != nil {
			sniffMap := make(map[string]any)
			if opts.SnifferHTTP {
				sniffMap["HTTP"] = map[string]any{"ports": []any{80, "8080-8880"}}
			}
			if opts.SnifferTLS {
				sniffMap["TLS"] = map[string]any{"ports": []any{443, 8443}}
			}
			if opts.SnifferQUIC {
				sniffMap["QUIC"] = map[string]any{"ports": []any{443, 8443}}
			}
			if len(sniffMap) > 0 {
				existing["sniff"] = sniffMap
			}
		}
		document["sniffer"] = existing
	case "disabled":
		if existing, ok := document["sniffer"].(map[string]any); ok && existing != nil {
			existing["enable"] = false
			document["sniffer"] = existing
		} else if injectDefaultWhenMissing {
			document["sniffer"] = map[string]any{"enable": false}
		}
	case "follow":
		if injectDefaultWhenMissing && document["sniffer"] == nil {
			document["sniffer"] = defaultTunnelSniffer()
		}
	}
}

func defaultTunnelSniffer() map[string]any {
	return map[string]any{
		"enable":               true,
		"force-dns-mapping":    true,
		"parse-pure-ip":        true,
		"override-destination": false,
		"skip-domain":          []string{"Mijia Cloud", "+.push.apple.com"},
		"sniff": map[string]any{
			"HTTP": map[string]any{
				"ports": []any{80, "8080-8880"},
			},
			"TLS": map[string]any{
				"ports": []any{443, 8443},
			},
			"QUIC": map[string]any{
				"ports": []any{443, 8443},
			},
		},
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
	document, raw, _, _, _, err := inlineProviderDocument(content, directory, false)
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

// CompileResourceConfigurationForTarget 按目标平台生成运行配置与脱敏适配报告（使用默认核心设置）。
func CompileResourceConfigurationForTarget(content []byte, directory, target string) ([]byte, []byte, error) {
	return CompileResourceConfigurationWithOptions(content, directory, target, nil)
}

// CompileResourceConfigurationWithOptions 按目标平台与核心覆写选项生成运行配置与脱敏适配报告。
func CompileResourceConfigurationWithOptions(content []byte, directory, target string, optionsJSON []byte) ([]byte, []byte, error) {
	clearLastResourceDiagnostic()
	opts, err := ParseCoreCompileOptions(optionsJSON)
	if err != nil {
		return nil, nil, err
	}
	document, raw, _, total, resourceCount, err := inlineProviderDocument(content, directory, true)
	if err != nil {
		return nil, nil, err
	}
	// 应用用户显式指定的 Geo 数据库模式覆写。
	switch opts.GeodataMode {
	case "mmdb":
		raw.GeodataMode = false
		document["geodata-mode"] = false
	case "dat":
		raw.GeodataMode = true
		document["geodata-mode"] = true
	}
	// 系统隧道目标若已暂存 Country.mmdb（Meta-geoip0 全分类）且未强制使用 GeoIP.dat，
	// 自动切换至 geodata-mode: false 以启用只读 mmap，避免 16+ MiB GeoIP.dat 占用扩展 Go 堆。
	if normalizeTarget(target) == TargetAppleTunnel && opts.GeodataMode == "follow" && raw.GeodataMode {
		mmdbPath := filepath.Join(directory, "resources", resourceFilename("geodata", "mmdb"))
		geoipPath := filepath.Join(directory, "resources", resourceFilename("geodata", "geoip"))
		if info, statErr := os.Lstat(mmdbPath); statErr == nil && info.Mode().IsRegular() {
			if _, geoipErr := os.Lstat(geoipPath); os.IsNotExist(geoipErr) {
				raw.GeodataMode = false
				document["geodata-mode"] = false
			}
		}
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
		if strings.TrimSpace(asString(document["geodata-loader"])) == "" {
			document["geodata-loader"] = "memconservative"
		}
		document["geox-url"] = map[string]string{"geoip": "", "geosite": "", "mmdb": "", "asn": ""}
		resourceCount += len(marker.Files)
		for _, f := range marker.Files {
			total += f.ByteCount
		}
	}
	report, skipped, err := adaptForTarget(document, raw, target, opts)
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
