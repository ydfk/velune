package corebridge

import (
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"path/filepath"
	"strings"
	"unicode"
	"unicode/utf8"

	"github.com/metacubex/mihomo/common/convert"
	"go.yaml.in/yaml/v3"
)

const MaxNodeURIInputSize = 1024 * 1024
const MaxNodeURILineSize = 16 * 1024
const MaxNodeURICount = 256
const MaxNodeURIResultSize = 4 * 1024 * 1024
const nodeURIGroup = "Velune"

type NodeURIError struct {
	Line int    `json:"line"`
	Code string `json:"code"`
}

func (e *NodeURIError) Error() string        { return fmt.Sprintf("node URI %s at line %d", e.Code, e.Line) }
func uriFailure(line int, code string) error { return &NodeURIError{Line: line, Code: code} }

type NodeURISummary struct {
	Name                         string `json:"name"`
	Type                         string `json:"type"`
	SkipsCertificateVerification bool   `json:"skipsCertificateVerification"`
}
type NodeURIConversion struct {
	SchemaVersion int              `json:"schemaVersion"`
	SourceSHA256  string           `json:"sourceSHA256"`
	YAML          string           `json:"yaml"`
	Nodes         []NodeURISummary `json:"nodes"`
}
type nodeURILine struct {
	text string
	line int
}

// 只生成本地配置并调用离线校验；不应用运行配置、请求订阅或创建资料。
func ConvertNodeURIs(content []byte, directory string) (encoded []byte, err error) {
	// 最外层边界只返回固定代码，不暴露第三方 panic 或错误中的 URI。
	defer func() {
		if recover() != nil {
			encoded = nil
			err = uriFailure(0, "unavailable")
		}
	}()
	if !filepath.IsAbs(directory) {
		return nil, uriFailure(0, "invalidDirectory")
	}
	lines, err := nodeURILines(content)
	if err != nil {
		return nil, err
	}
	entries := make([]*checkedNodeURI, 0, len(lines))
	for _, line := range lines {
		entry, err := checkNodeURI(line.text)
		if err != nil {
			return nil, uriFailure(line.line, err.Error())
		}
		entries = append(entries, entry)
	}
	nodes := make([]map[string]any, 0, len(entries))
	summaries := make([]NodeURISummary, 0, len(entries))
	names := map[string]bool{"DIRECT": true, "REJECT": true, "REJECT-DROP": true, "PASS": true, "PASS-RULE": true, "COMPATIBLE": true, "GLOBAL": true, nodeURIGroup: true}
	for index, entry := range entries {
		converted, err := convert.ConvertsV2Ray([]byte(entry.conversionText()))
		if err != nil || len(converted) != 1 {
			return nil, uriFailure(lines[index].line, "conversionFailed")
		}
		node := converted[0]
		if node["type"] != entry.url.Scheme {
			return nil, uriFailure(lines[index].line, "conversionFailed")
		}
		entry.apply(node)
		name := nodeURIName(entry.url.Fragment, entry.url.Scheme, names)
		node["name"] = name
		nodes = append(nodes, node)
		insecure, _ := node["skip-cert-verify"].(bool)
		summaries = append(summaries, NodeURISummary{Name: name, Type: entry.url.Scheme, SkipsCertificateVerification: insecure})
	}
	members := make([]string, len(summaries))
	for index, node := range summaries {
		members[index] = node.Name
	}
	document := map[string]any{
		"mode": "rule", "proxies": nodes,
		"proxy-groups": []any{map[string]any{"name": nodeURIGroup, "type": "select", "proxies": members}},
		"rules":        []string{"MATCH," + nodeURIGroup},
	}
	yamlBytes, err := yaml.Marshal(document)
	if err != nil || len(yamlBytes) > MaxConfigurationSize {
		return nil, uriFailure(0, "exceedsLimit")
	}
	if _, err := ValidateConfiguration(yamlBytes, directory); err != nil {
		if errors.Is(err, ErrAlreadyRunning) {
			return nil, uriFailure(0, "busy")
		}
		return nil, uriFailure(0, "coreRejected")
	}
	digest := sha256.Sum256(content)
	result := NodeURIConversion{SchemaVersion: 1, SourceSHA256: hex.EncodeToString(digest[:]), YAML: string(yamlBytes), Nodes: summaries}
	encoded, err = json.Marshal(result)
	if err != nil || len(encoded) > MaxNodeURIResultSize {
		return nil, uriFailure(0, "exceedsLimit")
	}
	return encoded, nil
}

func nodeURILines(content []byte) ([]nodeURILine, error) {
	if len(content) == 0 {
		return nil, uriFailure(0, "empty")
	}
	if len(content) > MaxNodeURIInputSize {
		return nil, uriFailure(0, "exceedsLimit")
	}
	if !utf8.Valid(content) {
		return nil, uriFailure(0, "invalidEncoding")
	}
	text := string(content)
	if !strings.Contains(text, "://") {
		compact := strings.Map(func(r rune) rune {
			if r == ' ' || r == '\t' || r == '\r' || r == '\n' {
				return -1
			}
			return r
		}, text)
		decoded, ok := nodeURIBase64(compact)
		if !ok || !utf8.Valid(decoded) {
			return nil, uriFailure(0, "invalidEncoding")
		}
		text = string(decoded)
	}
	lines := []nodeURILine{}
	for index, line := range strings.Split(text, "\n") {
		line = strings.TrimSpace(line)
		if line == "" {
			continue
		}
		if len(line) > MaxNodeURILineSize || len(lines) == MaxNodeURICount {
			return nil, uriFailure(index+1, "exceedsLimit")
		}
		if strings.IndexFunc(line, func(r rune) bool { return unicode.IsControl(r) || unicode.IsSpace(r) }) >= 0 {
			return nil, uriFailure(index+1, "invalidURI")
		}
		lines = append(lines, nodeURILine{text: line, line: index + 1})
	}
	if len(lines) == 0 {
		return nil, uriFailure(0, "empty")
	}
	return lines, nil
}

func nodeURIBase64(text string) ([]byte, bool) {
	if text == "" || len(text) > MaxNodeURIInputSize {
		return nil, false
	}
	for _, encoding := range []*base64.Encoding{base64.RawStdEncoding.Strict(), base64.StdEncoding.Strict(), base64.RawURLEncoding.Strict(), base64.URLEncoding.Strict()} {
		if value, err := encoding.DecodeString(text); err == nil {
			return value, true
		}
	}
	return nil, false
}

func nodeURIName(raw, kind string, used map[string]bool) string {
	base := strings.TrimSpace(strings.Map(func(r rune) rune {
		if unicode.IsControl(r) || unicode.Is(unicode.Cf, r) {
			return -1
		}
		return r
	}, raw))
	if base == "" {
		base = strings.ToUpper(kind)
	}
	// 留出编号空间，按完整 UTF-8 字符截断。
	for len(base) > 120 {
		_, size := utf8.DecodeLastRuneInString(base)
		base = base[:len(base)-size]
	}
	candidate := base
	for number := 2; used[candidate]; number++ {
		candidate = fmt.Sprintf("%s (%d)", base, number)
	}
	used[candidate] = true
	return candidate
}
