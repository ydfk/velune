package corebridge

import (
	"bytes"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"io"
	"regexp"
	"strconv"
	"strings"
	"unicode/utf8"

	"github.com/metacubex/mihomo/config"
	"go.yaml.in/yaml/v3"
)

// 诊断只携带有限代码、结构位置和摘要，不携带原文、动态名称或内核错误字符串。
type ConfigurationIssue struct {
	SchemaVersion int                         `json:"schemaVersion"`
	SourceSHA256  string                      `json:"sourceSHA256"`
	Code          string                      `json:"code"`
	Section       string                      `json:"section"`
	Index         *int                        `json:"index,omitempty"`
	Position      *ConfigurationIssuePosition `json:"position,omitempty"`
}
type ConfigurationIssuePosition struct {
	Line   int    `json:"line"`
	Column *int   `json:"column,omitempty"`
	Kind   string `json:"kind"`
}

var yamlIssueLine = regexp.MustCompile(`^(?:yaml: )?line ([0-9]+):`)

func issuePosition(content []byte, line int, column *int, kind string) *ConfigurationIssuePosition {
	text := strings.ReplaceAll(string(content), "\r\n", "\n")
	text = strings.NewReplacer("\r", "\n", "\u0085", "\n", "\u2028", "\n", "\u2029", "\n").Replace(text)
	lines := strings.Split(text, "\n")
	if line < 1 || line > len(lines) {
		return nil
	}
	if column != nil && (*column < 1 || *column > utf8.RuneCountInString(lines[line-1])+1) {
		return nil
	}
	return &ConfigurationIssuePosition{Line: line, Column: column, Kind: kind}
}
func parserIssuePosition(content []byte, err error) *ConfigurationIssuePosition {
	message := err.Error()
	var typed *yaml.TypeError
	if errors.As(err, &typed) {
		if len(typed.Errors) == 0 {
			return nil
		}
		message = typed.Errors[0]
	}
	match := yamlIssueLine.FindStringSubmatch(message)
	if match == nil {
		return nil
	}
	line, err := strconv.Atoi(match[1])
	if err != nil {
		return nil
	}
	return issuePosition(content, line, nil, "parser")
}
func issueAt(base ConfigurationIssue, content []byte, code, section string, index *int, node *yaml.Node) ConfigurationIssue {
	base.Code, base.Section, base.Index = code, section, index
	if node != nil {
		column := node.Column
		base.Position = issuePosition(content, node.Line, &column, "entry")
	}
	return base
}
func yamlResolved(node *yaml.Node) *yaml.Node {
	seen := map[*yaml.Node]bool{}
	for node != nil && node.Kind == yaml.AliasNode {
		if seen[node] {
			return nil
		}
		seen[node] = true
		node = node.Alias
	}
	return node
}
func yamlValue(node *yaml.Node, name string) *yaml.Node {
	node = yamlResolved(node)
	if node == nil || node.Kind != yaml.MappingNode {
		return nil
	}
	for i := 0; i+1 < len(node.Content); i += 2 {
		if node.Content[i].Value == name {
			return node.Content[i+1]
		}
	}
	return nil
}
func yamlItem(node *yaml.Node, index int) *yaml.Node {
	node = yamlResolved(node)
	if node == nil || node.Kind != yaml.SequenceNode || index < 0 || index >= len(node.Content) {
		return nil
	}
	return node.Content[index]
}

// 只在本次实际校验失败后调用。没有发现可独立证明的错误不等于配置有效。
func ExplainConfigurationFailure(content []byte) ConfigurationIssue {
	sum := sha256.Sum256(content)
	base := ConfigurationIssue{SchemaVersion: 1, SourceSHA256: hex.EncodeToString(sum[:]), Code: "coreRejected", Section: "root"}
	if len(content) > MaxConfigurationSize {
		base.Code = "inputLimit"
		return base
	}
	if !utf8.Valid(content) || bytes.ContainsRune(content, 0) {
		base.Code = "encoding"
		return base
	}
	decoder := yaml.NewDecoder(bytes.NewReader(content))
	var node yaml.Node
	if err := decoder.Decode(&node); err != nil {
		base.Code = "yamlSyntax"
		base.Position = parserIssuePosition(content, err)
		return base
	}
	if len(node.Content) != 1 || node.Content[0].Kind != yaml.MappingNode {
		return issueAt(base, content, "yamlStructure", "root", nil, &node)
	}
	if err := checkYAML(&node); err != nil {
		base.Code = "yamlLimit"
		return base
	}
	var extra yaml.Node
	if err := decoder.Decode(&extra); err != io.EOF {
		if err != nil {
			base.Code = "yamlSyntax"
			base.Position = parserIssuePosition(content, err)
			return base
		}
		return issueAt(base, content, "multipleDocuments", "root", nil, &extra)
	}
	raw, err := config.UnmarshalRawConfig(content)
	if err != nil {
		base.Code = "yamlType"
		base.Position = parserIssuePosition(content, err)
		return base
	}
	return explainSourceReferences(base, content, node.Content[0], raw)
}
