package corebridge

import (
	"bytes"
	"crypto/sha256"
	"encoding/hex"
	"os"
	"path/filepath"
	"strings"

	"go.yaml.in/yaml/v3"
)

const (
	stagedRulesManifestKey = "velune-staged-rules"
	// 小型规则集保持 inline 以兼容规则浏览与历史快照；大型规则集直读本地文件避免膨胀主 YAML。
	inlineRuleMaxCount = 2048
	inlineRuleMaxBytes = 128 * 1024
)

type stagedRuleAssetManifest struct {
	Name      string `yaml:"name" json:"name"`
	Filename  string `yaml:"filename" json:"filename"`
	Format    string `yaml:"format" json:"format"`
	ByteCount int    `yaml:"byte-count" json:"byteCount"`
	SHA256    string `yaml:"sha256" json:"sha256"`
	RuleCount int    `yaml:"rule-count" json:"ruleCount"`
}

type stagedRulesManifest struct {
	SchemaVersion int                       `yaml:"schema-version" json:"schemaVersion"`
	Files         []stagedRuleAssetManifest `yaml:"files" json:"files"`
}

func (m *stagedRulesManifest) byName() map[string]stagedRuleAssetManifest {
	if m == nil {
		return nil
	}
	result := make(map[string]stagedRuleAssetManifest, len(m.Files))
	for _, item := range m.Files {
		result[item.Name] = item
	}
	return result
}

func decodeStagedRulesManifest(content []byte) (*stagedRulesManifest, error) {
	var wrapper struct {
		Manifest yaml.Node `yaml:"velune-staged-rules"`
	}
	if yaml.Unmarshal(content, &wrapper) != nil {
		return nil, ErrConfiguration
	}
	return parseStagedRulesManifestNode(wrapper.Manifest)
}

func parseStagedRulesManifestNode(node yaml.Node) (*stagedRulesManifest, error) {
	if node.Kind == 0 {
		return nil, nil
	}
	var value any
	if node.Decode(&value) != nil {
		return nil, ErrResource
	}
	encoded, err := yaml.Marshal(value)
	if err != nil || len(encoded) > MaxResourceInventorySize {
		return nil, ErrResource
	}
	var result stagedRulesManifest
	decoder := yaml.NewDecoder(bytes.NewReader(encoded))
	decoder.KnownFields(true)
	if decoder.Decode(&result) != nil || result.SchemaVersion != 1 || len(result.Files) < 1 || len(result.Files) > MaxResourceCount {
		return nil, ErrResource
	}
	seen := make(map[string]bool, len(result.Files))
	total := 0
	for _, file := range result.Files {
		if file.Name == "" || seen[file.Name] || file.Filename != resourceFilename("rule", file.Name) {
			return nil, ErrResource
		}
		if file.Format != "mrs" && file.Format != "yaml" && file.Format != "text" {
			return nil, ErrResource
		}
		if file.ByteCount < 1 || file.ByteCount > MaxResourceSize || file.ByteCount > MaxResourceTotal-total || file.RuleCount < 0 {
			return nil, ErrResource
		}
		if len(file.SHA256) != 64 || file.SHA256 != strings.ToLower(file.SHA256) {
			return nil, ErrResource
		}
		digest, err := hex.DecodeString(file.SHA256)
		if err != nil || len(digest) != sha256.Size {
			return nil, ErrResource
		}
		seen[file.Name] = true
		total += file.ByteCount
	}
	return &result, nil
}

func isStagedRuleProvider(manifest *stagedRulesManifest, name string, mapping map[string]any) bool {
	if manifest == nil || normalizedStringField(mapping, "type") != "file" {
		return false
	}
	rawPath, ok := mapping["path"].(string)
	if !ok {
		return false
	}
	for _, file := range manifest.Files {
		if file.Name == name && rawPath == "./rules/"+file.Filename {
			return true
		}
	}
	return false
}

// prepareStagedRuleFiles 将受控规则文件流式校验复制到会话临时目录的 rules/ 子目录。
func prepareStagedRuleFiles(staged *stagedRulesManifest, directory, home string) error {
	if staged == nil || len(staged.Files) == 0 {
		return nil
	}
	rulesDir := filepath.Join(home, "rules")
	if err := os.MkdirAll(rulesDir, 0700); err != nil {
		setLastResourceDiagnostic("stageRules", "rule", "", "rulesDirUnavailable", 0, 0)
		return ErrResource
	}
	for _, entry := range staged.Files {
		request := ResourceRequest{Filename: entry.Filename, MaximumSize: entry.ByteCount}
		targetPath := filepath.Join(rulesDir, entry.Filename)
		byteCount, actualSHA, err := stageAndHashGeoFile(directory, request, targetPath)
		if err != nil {
			setLastResourceDiagnostic("stageRules", "rule", entry.Name, "ruleFileUnavailable", byteCount, entry.ByteCount)
			return err
		}
		if byteCount != entry.ByteCount || actualSHA != entry.SHA256 {
			setLastResourceDiagnostic("stageRules", "rule", entry.Name, "ruleDigestMismatch", byteCount, entry.ByteCount)
			return ErrResource
		}
	}
	return nil
}

// isNativeYAMLMappingPayload 检查规则文件是否为无 BOM 且包含 payload 字段的单文档 YAML Mapping，
// 以便大型 YAML 规则集安全直读而无需展开为 inline。
func isNativeYAMLMappingPayload(content []byte) bool {
	if bytes.HasPrefix(content, []byte{0xEF, 0xBB, 0xBF}) {
		return false
	}
	var doc struct {
		Payload []any `yaml:"payload"`
	}
	decoder := yaml.NewDecoder(bytes.NewReader(content))
	if decoder.Decode(&doc) != nil {
		return false
	}
	return len(doc.Payload) > 0
}
