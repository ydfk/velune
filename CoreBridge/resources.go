package corebridge

import (
	"bytes"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"io"
	"net/http"
	"net/netip"
	"net/url"
	"path"
	"sort"
	"strconv"
	"strings"
	"unicode/utf8"

	"github.com/metacubex/mihomo/common/convert"
	"github.com/metacubex/mihomo/component/trie"
	"github.com/metacubex/mihomo/config"
	"go.yaml.in/yaml/v3"
)

var ErrResource = errors.New("resource invalid or unavailable")
var ErrResourceUnsupported = errors.New("resource format or download route is unsupported")

type ResourceRequest struct {
	Filename    string              `json:"filename"`
	Kind        string              `json:"kind"`
	Name        string              `json:"name"`
	Type        string              `json:"type"`
	Source      string              `json:"source"`
	Headers     map[string][]string `json:"headers"`
	MaximumSize int                 `json:"maximumSize"`
}

type ResourcePlan struct {
	SchemaVersion int               `json:"schemaVersion"`
	Resources     []ResourceRequest `json:"resources"`
}

func resourceFilename(kind, name string) string {
	digest := sha256.Sum256([]byte(kind + "\x00" + name))
	return hex.EncodeToString(digest[:]) + ".dat"
}

func PlanResources(content []byte) (ResourcePlan, error) {
	clearLastResourceDiagnostic()
	plan := ResourcePlan{SchemaVersion: 1, Resources: []ResourceRequest{}}
	raw, err := readRawConfiguration(content)
	if err != nil {
		return plan, err
	}
	stagedRules, err := decodeStagedRulesManifest(content)
	if err != nil {
		return plan, err
	}
	if len(raw.ProxyProvider)+len(raw.RuleProvider) > MaxResourceCount {
		setLastResourceDiagnostic("plan", "config", "", "providerCountExceeded", len(raw.ProxyProvider)+len(raw.RuleProvider), MaxResourceCount)
		return plan, ErrConfigurationLimit
	}
	for _, group := range []struct {
		kind   string
		values map[string]map[string]any
	}{
		{"proxy", raw.ProxyProvider}, {"rule", raw.RuleProvider},
	} {
		names := make([]string, 0, len(group.values))
		for name := range group.values {
			names = append(names, name)
		}
		sort.Strings(names)
		for _, name := range names {
			mapping := group.values[name]
			kind := normalizedStringField(mapping, "type")
			if group.kind == "rule" {
				if err := validateRuleResourceFormat(mapping); err != nil {
					return plan, err
				}
			}
			if kind == "inline" {
				continue
			}
			if group.kind == "rule" && isStagedRuleProvider(stagedRules, name, mapping) {
				continue
			}
			if len(plan.Resources) >= MaxResourceCount {
				setLastResourceDiagnostic("plan", group.kind, name, "resourceCountExceeded", len(plan.Resources)+1, MaxResourceCount)
				return plan, ErrConfigurationLimit
			}
			request := ResourceRequest{Filename: resourceFilename(group.kind, name), Kind: group.kind, Name: name, Type: kind, Headers: map[string][]string{}, MaximumSize: MaxResourceSize}
			if group.kind == "proxy" {
				request.MaximumSize = MaxConfigurationSize
			}
			if secret, ok := mapping["age-secret-key"].(string); ok && strings.TrimSpace(secret) != "" {
				return plan, ErrResourceUnsupported
			}
			// 外部资源统一在宿主准备阶段经系统网络拉取，编译时移除 proxy 字段并冻结为 inline。
			if limit, exists := mapping["size-limit"]; exists {
				n, err := strconv.ParseInt(strings.TrimSpace(toScalar(limit)), 10, 64)
				if err != nil || n < 0 {
					return plan, ErrResource
				}
				if n > 0 && n < int64(request.MaximumSize) {
					request.MaximumSize = int(n)
				}
			}
			switch kind {
			case "http":
				request.Source, _ = mapping["url"].(string)
				parsed, err := url.Parse(request.Source)
				if err != nil || len(request.Source) > 16384 || parsed.Hostname() == "" || parsed.User != nil || (parsed.Scheme != "https" && parsed.Scheme != "http") {
					return plan, ErrResource
				}
				if value, exists := mapping["header"]; exists {
					encoded, err := yaml.Marshal(value)
					if err != nil || yaml.Unmarshal(encoded, &request.Headers) != nil || len(request.Headers) > 32 {
						return plan, ErrResource
					}
					for key, values := range request.Headers {
						// 忽略订阅里常见的无害传输头，其余危险头仍严格拒绝。
						switch strings.ToLower(key) {
						case "accept-encoding", "connection", "content-length", "if-none-match", "if-modified-since":
							delete(request.Headers, key)
							continue
						}
						if !validResourceHeader(key, values) {
							return plan, ErrResource
						}
					}
				}
				if request.Headers == nil {
					request.Headers = map[string][]string{}
				}
			case "file":
				original, _ := mapping["path"].(string)
				clean := path.Clean(original)
				if original == "" || clean == "." || strings.Contains(original, "\\") || path.IsAbs(clean) || clean == ".." || strings.HasPrefix(clean, "../") || len(original) > 4096 {
					return plan, ErrResource
				}
				request.Source = clean
			default:
				return plan, ErrResourceUnsupported
			}
			plan.Resources = append(plan.Resources, request)
		}
	}
	geodata, err := geoResourceRequests(content, raw)
	if err != nil {
		return plan, err
	}
	if len(raw.ProxyProvider)+len(raw.RuleProvider)+len(geodata) > MaxResourceCount {
		setLastResourceDiagnostic("plan", "geodata", "", "resourceCountExceeded", len(raw.ProxyProvider)+len(raw.RuleProvider)+len(geodata), MaxResourceCount)
		return plan, ErrConfigurationLimit
	}
	plan.Resources = append(plan.Resources, geodata...)
	return plan, nil
}

// normalizedStringField 提取字符串字段并做去空白与小写规范化，兼容 YAML 中留空导致的 nil 与大小写变体。
func normalizedStringField(mapping map[string]any, key string) string {
	value, ok := mapping[key].(string)
	if !ok {
		return ""
	}
	return strings.ToLower(strings.TrimSpace(value))
}

func toScalar(value any) string {
	switch v := value.(type) {
	case int:
		return strconv.Itoa(v)
	case int64:
		return strconv.FormatInt(v, 10)
	case uint64:
		return strconv.FormatUint(v, 10)
	case string:
		return v
	default:
		return ""
	}
}

func validResourceHeader(key string, values []string) bool {
	if key == "" || len(key) > 128 || len(values) == 0 || len(values) > 16 {
		return false
	}
	for _, c := range key {
		if !(c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' || c >= '0' && c <= '9' || strings.ContainsRune("!#$%&'*+-.^_`|~", c)) {
			return false
		}
	}
	switch strings.ToLower(key) {
	case "host", "cookie", "content-length", "connection", "transfer-encoding", "proxy-authorization", "if-none-match", "if-modified-since", "range", "accept-encoding":
		return false
	}
	total := 0
	for _, value := range values {
		total += len(value)
		if total > 8192 {
			return false
		}
		for _, character := range value {
			if character < 32 && character != 9 || character == 127 {
				return false
			}
		}
	}
	return http.CanonicalHeaderKey(key) != ""
}

func cleanRuleLine(raw string) string {
	line := strings.TrimSpace(raw)
	if line == "" || strings.HasPrefix(line, "#") || strings.HasPrefix(line, "//") || strings.HasPrefix(line, ";") {
		return ""
	}
	if len(line) >= 2 && ((line[0] == '\'' && line[len(line)-1] == '\'') || (line[0] == '"' && line[len(line)-1] == '"')) {
		line = strings.TrimSpace(line[1 : len(line)-1])
	}
	if line == "" || strings.HasPrefix(line, "#") || strings.HasPrefix(line, "//") || strings.HasPrefix(line, ";") {
		return ""
	}
	return line
}

func parseTextRules(content []byte) ([]string, error) {
	payload := []string{}
	hasMeaningfulLine := false
	for _, rawLine := range strings.Split(string(content), "\n") {
		trimmed := strings.TrimSpace(rawLine)
		if trimmed == "" || strings.HasPrefix(trimmed, "#") || strings.HasPrefix(trimmed, "//") || strings.HasPrefix(trimmed, ";") {
			continue
		}
		hasMeaningfulLine = true
		line := cleanRuleLine(trimmed)
		if line == "" {
			continue
		}
		payload = append(payload, line)
	}
	if len(payload) > maxMRSRules {
		return nil, ErrConfigurationLimit
	}
	if hasMeaningfulLine && len(payload) == 0 {
		return nil, ErrResource
	}
	return payload, nil
}

func validateRuleEntries(values []string, behavior string) error {
	total := 0
	for _, value := range values {
		if len(value) >= MaxConfigurationSize-total {
			setLastResourceDiagnostic("validate", "rule", "", "expandedRuleSizeExceeded", total+len(value), MaxConfigurationSize)
			return ErrConfigurationLimit
		}
		total += len(value)
		switch behavior {
		case "ipcidr":
			if _, err := netip.ParsePrefix(value); err != nil {
				return ErrResource
			}
		case "domain":
			if _, err := trie.ValidAndSplitDomain(value); err != nil {
				return ErrResource
			}
		}
	}
	return nil
}

func resourcePayload(content []byte, kind string, mapping map[string]any) (any, error) {
	// 兼容带 UTF-8 BOM 的订阅与规则文件。
	content = bytes.TrimPrefix(content, []byte{0xEF, 0xBB, 0xBF})
	format := normalizedStringField(mapping, "format")
	behavior := normalizedStringField(mapping, "behavior")
	if kind == "rule" && format == "mrs" {
		return mrsResourcePayload(content, behavior)
	}
	if !utf8.Valid(content) || bytes.ContainsRune(content, 0) {
		return nil, ErrResource
	}
	if kind == "rule" && format == "text" {
		values, err := parseTextRules(content)
		if err != nil {
			return nil, err
		}
		if err := validateRuleEntries(values, behavior); err != nil {
			return nil, err
		}
		return values, nil
	}
	if kind == "proxy" {
		var node yaml.Node
		decoder := yaml.NewDecoder(bytes.NewReader(content))
		if decoder.Decode(&node) == nil && len(node.Content) == 1 && node.Content[0].Kind == yaml.MappingNode {
			if err := checkYAML(&node); err != nil {
				return nil, err
			}
			var extra yaml.Node
			if decoder.Decode(&extra) != io.EOF {
				return nil, ErrResource
			}
			var payload struct {
				Proxies []map[string]any `yaml:"proxies"`
			}
			if node.Decode(&payload) != nil || len(payload.Proxies) == 0 {
				return nil, ErrResource
			}
			return payload.Proxies, nil
		}
		// 兼容 Base64 编码或明文节点 URI 列表格式的 proxy-provider。
		if bytes.Contains(content, []byte("\n---")) || bytes.HasPrefix(bytes.TrimSpace(content), []byte("---")) {
			return nil, ErrResource
		}
		converted, err := convert.ConvertsV2Ray(content)
		if err != nil || len(converted) == 0 || len(converted) > 4096 {
			return nil, ErrResource
		}
		return converted, nil
	}

	var node yaml.Node
	decoder := yaml.NewDecoder(bytes.NewReader(content))
	if decoder.Decode(&node) != nil || len(node.Content) != 1 {
		// 对未显式声明 format: text 的纯文本规则集做安全回退，拒绝多文档与锚点。
		if bytes.Contains(content, []byte("---")) || bytes.ContainsRune(content, '&') {
			return nil, ErrResource
		}
		values, err := parseTextRules(content)
		if err != nil {
			return nil, err
		}
		if err := validateRuleEntries(values, behavior); err != nil {
			return nil, err
		}
		return values, nil
	}
	if err := checkYAML(&node); err != nil {
		return nil, err
	}
	var extra yaml.Node
	if decoder.Decode(&extra) != io.EOF {
		return nil, ErrResource
	}

	var rawValues []string
	var explicitEmpty bool
	switch node.Content[0].Kind {
	case yaml.MappingNode:
		var payload struct {
			Payload []string `yaml:"payload"`
			Rules   []string `yaml:"rules"`
		}
		if node.Decode(&payload) != nil {
			return nil, ErrResource
		}
		if payload.Payload != nil {
			rawValues = payload.Payload
			explicitEmpty = len(rawValues) == 0
		} else if payload.Rules != nil {
			rawValues = payload.Rules
			explicitEmpty = len(rawValues) == 0
		} else {
			return nil, ErrResource
		}
	case yaml.SequenceNode:
		if node.Decode(&rawValues) != nil {
			return nil, ErrResource
		}
		explicitEmpty = len(rawValues) == 0
	default:
		if bytes.Contains(content, []byte("---")) || bytes.ContainsRune(content, '&') {
			return nil, ErrResource
		}
		values, err := parseTextRules(content)
		if err != nil {
			return nil, err
		}
		if err := validateRuleEntries(values, behavior); err != nil {
			return nil, err
		}
		return values, nil
	}

	cleaned := make([]string, 0, len(rawValues))
	for _, value := range rawValues {
		trimmed := strings.TrimSpace(value)
		if trimmed == "" {
			if len(rawValues) == 1 {
				return nil, ErrResource
			}
			continue
		}
		if item := cleanRuleLine(trimmed); item != "" {
			cleaned = append(cleaned, item)
		}
	}
	if len(cleaned) == 0 && !explicitEmpty {
		return nil, ErrResource
	}
	if len(cleaned) > maxMRSRules {
		return nil, ErrConfigurationLimit
	}
	if err := validateRuleEntries(cleaned, behavior); err != nil {
		return nil, err
	}
	return cleaned, nil
}

// 校验只允许内嵌资源或已在 velune-staged-rules 清单中哈希绑定的受控规则文件。
func requirePreparedProviders(raw *config.RawConfig, stagedRules *stagedRulesManifest) error {
	for name, mapping := range raw.ProxyProvider {
		if normalizedStringField(mapping, "type") != "inline" {
			setLastResourceDiagnostic("validate", "proxy", name, "providerNotPrepared", 0, 0)
			return ErrProviderPrototype
		}
	}
	for name, mapping := range raw.RuleProvider {
		if normalizedStringField(mapping, "type") == "inline" || isStagedRuleProvider(stagedRules, name, mapping) {
			continue
		}
		setLastResourceDiagnostic("validate", "rule", name, "providerNotPrepared", 0, 0)
		return ErrProviderPrototype
	}
	return nil
}
