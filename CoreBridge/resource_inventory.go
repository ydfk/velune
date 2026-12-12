package corebridge

import (
	"encoding/json"
	"sort"

	"github.com/metacubex/mihomo/config"
)

const MaxResourceInventorySize = 256 * 1024

type ResourceDescriptor struct {
	ID                   string `json:"id"`
	Kind                 string `json:"kind"`
	Name                 string `json:"name"`
	SourceType           string `json:"sourceType"`
	Format               string `json:"format"`
	Behavior             string `json:"behavior"`
	DeclaredInlineCount  *int   `json:"declaredInlineCount,omitempty"`
	PreparedPayloadCount *int   `json:"preparedPayloadCount,omitempty"`
}
type ResourceInventory struct {
	SchemaVersion int                  `json:"schemaVersion"`
	Providers     []ResourceDescriptor `json:"providers"`
}

func providerValues(raw *config.RawConfig, kind string) map[string]map[string]any {
	if kind == "proxy" {
		return raw.ProxyProvider
	}
	return raw.RuleProvider
}
func payloadCount(value any) (int, bool) {
	switch payload := value.(type) {
	case []any:
		return len(payload), true
	case []string:
		return len(payload), true
	}
	return 0, false
}

// 只导出白名单元数据；不输出资源 URL/请求头/本机路径，也不建立 provider 或下载。
func DescribeResources(source, compiled []byte) ([]byte, error) {
	if _, err := PlanResources(source); err != nil {
		return nil, err
	}
	raw, err := readRawConfiguration(source)
	if err != nil {
		return nil, err
	}
	var prepared *config.RawConfig
	if len(compiled) > 0 {
		prepared, err = readRawConfiguration(compiled)
		if err != nil {
			return nil, err
		}
	}
	inventory := ResourceInventory{SchemaVersion: 1, Providers: []ResourceDescriptor{}}
	for _, kind := range []string{"proxy", "rule"} {
		values := providerValues(raw, kind)
		names := make([]string, 0, len(values))
		for name := range values {
			names = append(names, name)
		}
		sort.Strings(names)
		for _, name := range names {
			if !validControlName(name) {
				return nil, ErrConfigurationLimit
			}
			mapping := values[name]
			typeName, _ := mapping["type"].(string)
			if typeName != "inline" && typeName != "http" && typeName != "file" {
				return nil, ErrResourceUnsupported
			}
			value := ResourceDescriptor{ID: resourceFilename(kind, name), Kind: kind, Name: name, SourceType: typeName, Format: "yaml", Behavior: ""}
			if kind == "rule" {
				if format, ok := mapping["format"].(string); ok && format != "" {
					value.Format = format
				}
				value.Behavior, _ = mapping["behavior"].(string)
				if value.Format != "yaml" && value.Format != "text" {
					return nil, ErrResourceUnsupported
				}
				if value.Behavior != "domain" && value.Behavior != "ipcidr" && value.Behavior != "classical" {
					return nil, ErrResource
				}
			}
			if typeName == "inline" {
				count, ok := payloadCount(mapping["payload"])
				if !ok {
					return nil, ErrResource
				}
				value.DeclaredInlineCount = &count
			}
			if prepared != nil {
				frozen := providerValues(prepared, kind)[name]
				if frozen == nil || frozen["type"] != "inline" {
					return nil, ErrResource
				}
				count, ok := payloadCount(frozen["payload"])
				if !ok {
					return nil, ErrResource
				}
				value.PreparedPayloadCount = &count
			}
			inventory.Providers = append(inventory.Providers, value)
		}
	}
	encoded, err := json.Marshal(inventory)
	if err != nil {
		return nil, ErrResource
	}
	if len(encoded) > MaxResourceInventorySize {
		return nil, ErrConfigurationLimit
	}
	return encoded, nil
}
