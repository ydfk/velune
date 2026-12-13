package corebridge

import (
	"bytes"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"io"
	"net/http"
	"net/url"
	"os"
	"path"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
	"unicode/utf8"

	"github.com/metacubex/mihomo/config"
	"go.yaml.in/yaml/v3"
)

const MaxResourceCount = 64
const MaxResourceSize = 16 * 1024 * 1024
const MaxResourceTotal = 64 * 1024 * 1024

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
	plan := ResourcePlan{SchemaVersion: 1, Resources: []ResourceRequest{}}
	raw, err := readRawConfiguration(content)
	if err != nil {
		return plan, err
	}
	if len(raw.ProxyProvider)+len(raw.RuleProvider) > MaxResourceCount {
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
			kind, _ := mapping["type"].(string)
			if group.kind == "rule" {
				if err := validateRuleResourceFormat(mapping); err != nil {
					return plan, err
				}
			}
			if kind == "inline" {
				continue
			}
			if len(plan.Resources) >= MaxResourceCount {
				return plan, ErrConfigurationLimit
			}
			request := ResourceRequest{Filename: resourceFilename(group.kind, name), Kind: group.kind, Name: name, Type: kind, Headers: map[string][]string{}, MaximumSize: MaxResourceSize}
			if group.kind == "proxy" {
				request.MaximumSize = MaxConfigurationSize
			}
			if secret, ok := mapping["age-secret-key"]; ok && secret != "" {
				return plan, ErrResourceUnsupported
			}
			if proxy, ok := mapping["proxy"]; ok && proxy != "" && proxy != "DIRECT" {
				return plan, ErrResourceUnsupported
			}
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
	return plan, nil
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

// 主 App 下载后只提交固定目录内的资源，内核不会自行下载或修改运行快照。
func CompileResourceConfiguration(content []byte, directory string) ([]byte, error) {
	if !filepath.IsAbs(directory) {
		return nil, ErrResource
	}
	plan, err := PlanResources(content)
	if err != nil {
		return nil, err
	}
	var document map[string]any
	if err := yaml.Unmarshal(content, &document); err != nil {
		return nil, ErrConfiguration
	}
	raw, err := readRawConfiguration(content)
	if err != nil {
		return nil, err
	}
	total, expandedRuleBytes := 0, 0
	for _, request := range plan.Resources {
		resourceDirectory := filepath.Join(directory, "resources")
		stat, err := os.Lstat(resourceDirectory)
		if err != nil || !stat.IsDir() || stat.Mode()&os.ModeSymlink != 0 {
			return nil, ErrResource
		}
		filename := filepath.Join(resourceDirectory, request.Filename)
		stat, err = os.Lstat(filename)
		if err != nil || !stat.Mode().IsRegular() || stat.Size() < 1 || stat.Size() > int64(request.MaximumSize) {
			return nil, ErrResource
		}
		file, err := os.Open(filename)
		if err != nil {
			return nil, ErrResource
		}
		resource, readErr := io.ReadAll(io.LimitReader(file, int64(request.MaximumSize)+1))
		file.Close()
		if readErr != nil || len(resource) == 0 || len(resource) > request.MaximumSize || len(resource) > MaxResourceTotal-total {
			return nil, ErrResource
		}
		total += len(resource)
		mapping := raw.ProxyProvider[request.Name]
		if request.Kind == "rule" {
			mapping = raw.RuleProvider[request.Name]
		}
		payload, err := resourcePayload(resource, request.Kind, mapping)
		if err != nil {
			return nil, err
		}
		// 合并前也限制规则展开总量，不能靠多个小压缩文件绕过准备内存边界。
		if request.Kind == "rule" {
			values, ok := payload.([]string)
			if !ok {
				return nil, ErrResource
			}
			for _, value := range values {
				if len(value) > MaxConfigurationSize-expandedRuleBytes {
					return nil, ErrConfigurationLimit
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
	compiled, err := yaml.Marshal(document)
	if err != nil || len(compiled) > MaxConfigurationSize {
		return nil, ErrConfigurationLimit
	}
	if _, err := ValidateConfiguration(compiled, directory); err != nil {
		return nil, err
	}
	return compiled, nil
}

func resourcePayload(content []byte, kind string, mapping map[string]any) (any, error) {
	if kind == "rule" && mapping["format"] == "mrs" {
		behavior, _ := mapping["behavior"].(string)
		return mrsResourcePayload(content, behavior)
	}
	if !utf8.Valid(content) || bytes.ContainsRune(content, 0) {
		return nil, ErrResource
	}
	if kind == "rule" && mapping["format"] == "text" {
		payload := []string{}
		for _, line := range strings.Split(string(content), "\n") {
			line = strings.TrimSpace(line)
			if line != "" && !strings.HasPrefix(line, "#") && !strings.HasPrefix(line, "//") {
				payload = append(payload, line)
			}
		}
		if len(payload) == 0 || len(payload) > 100000 {
			return nil, ErrResource
		}
		return payload, nil
	}
	var node yaml.Node
	decoder := yaml.NewDecoder(bytes.NewReader(content))
	if decoder.Decode(&node) != nil || len(node.Content) != 1 || node.Content[0].Kind != yaml.MappingNode {
		return nil, ErrResource
	}
	if err := checkYAML(&node); err != nil {
		return nil, err
	}
	var extra yaml.Node
	if decoder.Decode(&extra) != io.EOF {
		return nil, ErrResource
	}
	if kind == "proxy" {
		var payload struct {
			Proxies []map[string]any `yaml:"proxies"`
		}
		if node.Decode(&payload) != nil || len(payload.Proxies) == 0 {
			return nil, ErrResource
		}
		return payload.Proxies, nil
	}
	var payload struct {
		Payload []string `yaml:"payload"`
		Rules   []string `yaml:"rules"`
	}
	if node.Decode(&payload) != nil {
		return nil, ErrResource
	}
	values := payload.Payload
	if values == nil {
		values = payload.Rules
	}
	if len(values) == 0 {
		return nil, ErrResource
	}
	for _, value := range values {
		if strings.TrimSpace(value) == "" {
			return nil, ErrResource
		}
	}
	return values, nil
}

// 校验只允许内嵌资源；外部资源必须先由宿主准备，避免解析期间出现隐式下载。
func requirePreparedProviders(raw *config.RawConfig) error {
	for _, group := range []map[string]map[string]any{raw.ProxyProvider, raw.RuleProvider} {
		for _, mapping := range group {
			if mapping["type"] != "inline" {
				return ErrProviderPrototype
			}
		}
	}
	return nil
}

// Geo 数据库尚未进入资源事务，先拒绝引用，避免解析时隐式下载到临时目录。
func unpreparedGeodata(node *yaml.Node, raw *config.RawConfig) bool {
	if len(raw.DNS.Fallback) > 0 && (raw.DNS.FallbackFilter.GeoIP || len(raw.DNS.FallbackFilter.GeoSite) > 0) {
		return true
	}
	visited := map[*yaml.Node]bool{}
	var visit func(*yaml.Node) bool
	visit = func(current *yaml.Node) bool {
		if visited[current] {
			return false
		}
		visited[current] = true
		upper := strings.ToUpper(strings.TrimSpace(current.Value))
		if current.Kind == yaml.ScalarNode && (strings.HasPrefix(upper, "GEOSITE:") || strings.HasPrefix(upper, "GEOIP:") || strings.HasPrefix(upper, "IP-ASN:") || strings.Contains(upper, "GEOSITE,") || strings.Contains(upper, "GEOIP,") || strings.Contains(upper, "IP-ASN,")) {
			return true
		}
		if current.Alias != nil && visit(current.Alias) {
			return true
		}
		for _, child := range current.Content {
			if visit(child) {
				return true
			}
		}
		return false
	}
	return visit(node)
}
