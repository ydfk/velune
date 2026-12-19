package corebridge

import (
	"path/filepath"
	"strconv"
	"strings"

	"github.com/metacubex/mihomo/config"
	"go.yaml.in/yaml/v3"
)

// 第一步只冻结已有 provider；其 classical 载荷可能声明第二步才发现的 Geo 依赖。
func inlineProviderDocument(content []byte, directory string) (map[string]any, *config.RawConfig, int, error) {
	if !filepath.IsAbs(directory) {
		return nil, nil, 0, ErrResource
	}
	plan, err := PlanResources(content)
	if err != nil {
		return nil, nil, 0, err
	}
	var document map[string]any
	if yaml.Unmarshal(content, &document) != nil {
		return nil, nil, 0, ErrConfiguration
	}
	raw, err := readRawConfiguration(content)
	if err != nil {
		return nil, nil, 0, err
	}
	total, expandedRuleBytes := 0, 0
	for _, request := range plan.Resources {
		if request.Kind == "geodata" {
			continue
		}
		resource, err := readStagedResource(directory, request)
		if err != nil {
			return nil, nil, 0, err
		}
		if len(resource) > MaxResourceTotal-total {
			return nil, nil, 0, ErrConfigurationLimit
		}
		total += len(resource)
		mapping := raw.ProxyProvider[request.Name]
		if request.Kind == "rule" {
			mapping = raw.RuleProvider[request.Name]
		}
		payload, err := resourcePayload(resource, request.Kind, mapping)
		if err != nil {
			return nil, nil, 0, err
		}
		if request.Kind == "rule" {
			values, ok := payload.([]string)
			if !ok {
				return nil, nil, 0, ErrResource
			}
			for _, value := range values {
				if len(value) > MaxConfigurationSize-expandedRuleBytes {
					return nil, nil, 0, ErrConfigurationLimit
				}
				expandedRuleBytes += len(value)
			}
		}
		for _, key := range []string{"url", "path", "header", "proxy", "interval", "size-limit", "age-secret-key", "path-in-bundle"} {
			delete(mapping, key)
		}
		if request.Kind == "rule" && mapping["format"] == "mrs" {
			mapping["format"] = "yaml"
		}
		mapping["type"], mapping["payload"] = "inline", payload
	}
	if raw.ProxyProvider != nil {
		document["proxy-providers"] = raw.ProxyProvider
	}
	if raw.RuleProvider != nil {
		document["rule-providers"] = raw.RuleProvider
	}
	return document, raw, total, nil
}

// 只改运行副本。兼容其他客户端的端口别名，无法匹配完整 URL 的规则须向用户提示。
// 未知规则仍由内核和条数校验拒绝，禁止把整个规则集降级为空。
func adaptTunnelDocument(document map[string]any, raw *config.RawConfig) (int, error) {
	dns, _ := document["dns"].(map[string]any)
	if dns == nil {
		dns = make(map[string]any)
	}
	dns["enable"] = true
	if len(raw.DNS.NameServer) == 0 {
		dns["nameserver"] = config.DefaultRawConfig().DNS.NameServer
	}
	document["dns"] = dns
	skipped := 0
	for _, provider := range raw.RuleProvider {
		if provider["behavior"] != "classical" {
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
					return 0, ErrResource
				}
				values = append(values, value)
			}
		default:
			return 0, ErrResource
		}
		kept := values[:0]
		for _, value := range values {
			kind, rest, _ := strings.Cut(value, ",")
			switch kind {
			case "DEST-PORT":
				value = "DST-PORT," + rest
			case "URL-REGEX":
				if strings.TrimSpace(rest) == "" {
					return 0, ErrResource
				}
				skipped++
				continue
			}
			kept = append(kept, value)
		}
		if len(kept) == 0 {
			return 0, ErrResource
		}
		provider["payload"] = kept
	}
	return skipped, nil
}

func marshalResourceDocument(document map[string]any) ([]byte, error) {
	content, err := yaml.Marshal(document)
	if err != nil || len(content) > MaxConfigurationSize {
		return nil, ErrConfigurationLimit
	}
	return content, nil
}

// 不解析内核或下载；只根据已取得的 provider 字节返回完整 Geo 依赖。
func PlanResourcesWithInputs(content []byte, directory string) (ResourcePlan, error) {
	plan := ResourcePlan{SchemaVersion: 1, Resources: []ResourceRequest{}}
	document, raw, _, err := inlineProviderDocument(content, directory)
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
		return plan, ErrConfigurationLimit
	}
	return plan, nil
}

// provider 与数据库都来自同一次有界准备；运行快照绑定实际二进制摘要。
func CompileResourceConfiguration(content []byte, directory string) ([]byte, error) {
	document, raw, total, err := inlineProviderDocument(content, directory)
	if err != nil {
		return nil, err
	}
	frozen, err := marshalResourceDocument(document)
	if err != nil {
		return nil, err
	}
	requests, err := geoResourceRequests(frozen, raw)
	if err != nil {
		return nil, err
	}
	if len(raw.ProxyProvider)+len(raw.RuleProvider)+len(requests) > MaxResourceCount {
		return nil, ErrConfigurationLimit
	}
	marker, err := bindGeoAssets(content, requests, directory, total)
	if err != nil {
		return nil, err
	}
	if marker != nil {
		document[geoManifestKey] = marker
		document["geo-auto-update"] = false
		document["geodata-loader"] = "memconservative"
		document["geox-url"] = map[string]string{"geoip": "", "geosite": "", "mmdb": "", "asn": ""}
	}
	skipped, err := adaptTunnelDocument(document, raw)
	if err != nil {
		return nil, err
	}
	compiled, err := marshalResourceDocument(document)
	if err != nil {
		return nil, err
	}
	if skipped > 0 {
		compiled = append([]byte("# velune-skipped-url-regex: "+strconv.Itoa(skipped)+"\n"), compiled...)
		if len(compiled) > MaxConfigurationSize {
			return nil, ErrConfigurationLimit
		}
	}
	if _, err := ValidateConfiguration(compiled, directory); err != nil {
		return nil, err
	}
	return compiled, nil
}
