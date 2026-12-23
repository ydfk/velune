package corebridge

import (
	"bytes"
	"crypto/sha256"
	"encoding/hex"
	"net/url"
	"sort"
	"strings"

	"github.com/metacubex/mihomo/config"
	C "github.com/metacubex/mihomo/constant"
	RC "github.com/metacubex/mihomo/rules/common"
	"github.com/metacubex/mihomo/rules/logic"
	"go.yaml.in/yaml/v3"
)

const geoManifestKey = "velune-geodata"

var geoCanonicalNames = map[string]string{"geosite": "GeoSite.dat", "geoip": "GeoIP.dat", "mmdb": "Country.mmdb", "asn": "ASN.mmdb"}

type geoAssetManifest struct {
	Name      string `yaml:"name" json:"name"`
	Filename  string `yaml:"filename" json:"filename"`
	ByteCount int    `yaml:"byte-count" json:"byteCount"`
	SHA256    string `yaml:"sha256" json:"sha256"`
}
type geoManifest struct {
	SchemaVersion int                `yaml:"schema-version" json:"schemaVersion"`
	Files         []geoAssetManifest `yaml:"files" json:"files"`
}
type geoRuleCollector struct {
	names        map[string]bool
	dat          bool
	depth, calls int
}

func (g *geoRuleCollector) ip(country string) {
	if !strings.EqualFold(strings.TrimSpace(country), "lan") {
		if g.dat {
			g.names["geoip"] = true
		} else {
			g.names["mmdb"] = true
		}
	}
}

// 逻辑规则复用上游解析器的回调，只收集依赖，不构造 Geo matcher 或访问数据库。
func (g *geoRuleCollector) parse(kind, payload, target string, params []string, subRules map[string][]C.Rule) (C.Rule, error) {
	g.depth++
	g.calls++
	defer func() { g.depth-- }()
	if g.depth > 64 || g.calls > 1000000 {
		return nil, ErrConfigurationLimit
	}
	if kind == "AND" || kind == "OR" || kind == "NOT" || kind == "SUB-RULE" {
		depth, count := 0, 0
		for _, c := range payload {
			if c == '(' {
				depth++
				count++
			}
			if c == ')' {
				depth--
			}
			if depth > 64 || count > 1000000 {
				return nil, ErrConfigurationLimit
			}
		}
	}
	switch kind {
	case "GEOSITE":
		g.names["geosite"] = true
	case "GEOIP", "SRC-GEOIP":
		g.ip(payload)
	case "IP-ASN", "SRC-IP-ASN":
		g.names["asn"] = true
	case "AND":
		return logic.NewAND(payload, "DIRECT", g.parse)
	case "OR":
		return logic.NewOR(payload, "DIRECT", g.parse)
	case "NOT":
		return logic.NewNOT(payload, "DIRECT", g.parse)
	case "SUB-RULE":
		return logic.NewSubRule(payload, "", nil, g.parse)
	}
	return RC.NewMatch("DIRECT"), nil
}
func (g *geoRuleCollector) rule(value string, target bool) error {
	kind, payload, adapter, params := RC.ParseRulePayload(value, target)
	_, err := g.parse(kind, payload, adapter, params, nil)
	if err != nil {
		return err
	}
	return nil
}

// 只解码 Geo 相关字段，避免把冻结的节点与规则载荷再复制进通用字典。
type geoInputs struct {
	DNS         any       `yaml:"dns"`
	Sniffer     any       `yaml:"sniffer"`
	Manifest    yaml.Node `yaml:"velune-geodata"`
	StagedRules yaml.Node `yaml:"velune-staged-rules"`
}

func (inputs geoInputs) stagedRules() (*stagedRulesManifest, error) {
	return parseStagedRulesManifestNode(inputs.StagedRules)
}

func geoNeededNames(inputs geoInputs, raw *config.RawConfig) ([]string, error) {
	collector := geoRuleCollector{names: map[string]bool{}, dat: raw.GeodataMode}
	for _, rule := range raw.Rule {
		if err := collector.rule(rule, true); err != nil {
			return nil, ErrConfiguration
		}
	}
	for _, rules := range raw.SubRules {
		for _, rule := range rules {
			if err := collector.rule(rule, true); err != nil {
				return nil, ErrConfiguration
			}
		}
	}
	for _, mapping := range raw.RuleProvider {
		if mapping["type"] != "inline" || mapping["behavior"] != "classical" {
			continue
		}
		switch values := mapping["payload"].(type) {
		case []any:
			for _, v := range values {
				if text, ok := v.(string); ok {
					if err := collector.rule(text, false); err != nil {
						return nil, ErrConfiguration
					}
				}
			}
		case []string:
			for _, text := range values {
				if err := collector.rule(text, false); err != nil {
					return nil, ErrConfiguration
				}
			}
		}
	}
	if len(raw.DNS.Fallback) > 0 {
		if raw.DNS.FallbackFilter.GeoIP {
			collector.ip(raw.DNS.FallbackFilter.GeoIPCode)
		}
		if len(raw.DNS.FallbackFilter.GeoSite) > 0 {
			collector.names["geosite"] = true
		}
	}
	// DNS/嗅探中的前缀是数据依赖，不扫描节点秘密、日志或下载 URL。
	var visit func(any)
	visit = func(value any) {
		switch v := value.(type) {
		case string:
			lower := strings.ToLower(strings.TrimSpace(v))
			if strings.HasPrefix(lower, "geosite:") {
				collector.names["geosite"] = true
			}
			if strings.HasPrefix(lower, "geoip:") {
				collector.ip(strings.TrimPrefix(lower, "geoip:"))
			}
		case []any:
			for _, item := range v {
				visit(item)
			}
		case map[string]any:
			for key, item := range v {
				visit(key)
				visit(item)
			}
		}
	}
	visit(inputs.DNS)
	visit(inputs.Sniffer)
	names := []string{}
	for name := range collector.names {
		names = append(names, name)
	}
	sort.Strings(names)
	return names, nil
}
func decodeGeoManifest(content []byte) (*geoManifest, error) {
	var inputs geoInputs
	if yaml.Unmarshal(content, &inputs) != nil {
		return nil, ErrConfiguration
	}
	return inputs.manifest()
}

func (inputs geoInputs) manifest() (*geoManifest, error) {
	if inputs.Manifest.Kind == 0 {
		return nil, nil
	}
	var value any
	if inputs.Manifest.Decode(&value) != nil {
		return nil, ErrResource
	}
	encoded, err := yaml.Marshal(value)
	if err != nil || len(encoded) > 4096 {
		return nil, ErrResource
	}
	var result geoManifest
	decoder := yaml.NewDecoder(bytes.NewReader(encoded))
	decoder.KnownFields(true)
	if decoder.Decode(&result) != nil || result.SchemaVersion != 1 || len(result.Files) < 1 || len(result.Files) > 4 {
		return nil, ErrResource
	}
	seen := map[string]bool{}
	total := 0
	for _, file := range result.Files {
		if _, known := geoCanonicalNames[file.Name]; !known || seen[file.Name] || file.Filename != resourceFilename("geodata", file.Name) ||
			file.ByteCount < 1 || file.ByteCount > MaxResourceSize || file.ByteCount > MaxResourceTotal-total || len(file.SHA256) != 64 {
			return nil, ErrResource
		}
		digest, err := hex.DecodeString(file.SHA256)
		if err != nil || len(digest) != sha256.Size || file.SHA256 != strings.ToLower(file.SHA256) {
			return nil, ErrResource
		}
		seen[file.Name] = true
		total += file.ByteCount
	}
	return &result, nil
}
func geoDependencies(content []byte, raw *config.RawConfig) ([]string, *geoManifest, error) {
	var inputs geoInputs
	if yaml.Unmarshal(content, &inputs) != nil {
		return nil, nil, ErrConfiguration
	}
	return inputs.dependencies(raw)
}

func (inputs geoInputs) dependencies(raw *config.RawConfig) ([]string, *geoManifest, error) {
	names, err := geoNeededNames(inputs, raw)
	if err != nil {
		return nil, nil, err
	}
	marker, err := inputs.manifest()
	return names, marker, err
}

func geoResourceRequests(content []byte, raw *config.RawConfig) ([]ResourceRequest, error) {
	names, marker, err := geoDependencies(content, raw)
	if err != nil {
		return nil, err
	}
	urls := map[string]string{"geosite": raw.GeoXUrl.GeoSite, "geoip": raw.GeoXUrl.GeoIp, "mmdb": raw.GeoXUrl.Mmdb, "asn": raw.GeoXUrl.ASN}
	result := []ResourceRequest{}
	if marker != nil {
		required := map[string]bool{}
		for _, name := range names {
			required[name] = true
		}
		if len(required) != len(marker.Files) {
			return nil, ErrResource
		}
		for _, file := range marker.Files {
			if !required[file.Name] {
				return nil, ErrResource
			}
		}
	}
	for _, name := range names {
		request := ResourceRequest{Filename: resourceFilename("geodata", name), Kind: "geodata", Name: name, Type: "http", Source: urls[name], Headers: map[string][]string{}, MaximumSize: MaxResourceSize}
		if marker != nil {
			request.Type = "file"
			request.Source = geoCanonicalNames[name]
		} else {
			parsed, err := url.Parse(request.Source)
			if err != nil || len(request.Source) > 16384 || parsed.Hostname() == "" || parsed.User != nil || (parsed.Scheme != "https" && parsed.Scheme != "http") {
				return nil, ErrResource
			}
		}
		result = append(result, request)
	}
	return result, nil
}
