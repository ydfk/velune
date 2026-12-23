package corebridge

import (
	"encoding/json"
	"sort"

	"github.com/metacubex/mihomo/config"
)

const MaxResourceInventorySize = 2 * 1024 * 1024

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
	sourcePlan, err := PlanResources(source)
	if err != nil {
		return nil, err
	}
	raw, err := readRawConfiguration(source)
	if err != nil {
		return nil, err
	}
	var prepared *config.RawConfig
	var stagedByName map[string]stagedRuleAssetManifest
	if len(compiled) > 0 {
		prepared, err = readRawConfiguration(compiled)
		if err != nil {
			return nil, err
		}
		staged, err := decodeStagedRulesManifest(compiled)
		if err != nil {
			return nil, err
		}
		stagedByName = staged.byName()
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
			typeName := normalizedStringField(mapping, "type")
			if typeName != "inline" && typeName != "http" && typeName != "file" {
				return nil, ErrResourceUnsupported
			}
			value := ResourceDescriptor{ID: resourceFilename(kind, name), Kind: kind, Name: name, SourceType: typeName, Format: "yaml", Behavior: ""}
			if kind == "rule" {
				if format := normalizedStringField(mapping, "format"); format != "" {
					if format == "yml" {
						value.Format = "yaml"
					} else {
						value.Format = format
					}
				}
				value.Behavior = normalizedStringField(mapping, "behavior")
				if err := validateRuleResourceFormat(mapping); err != nil {
					return nil, err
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
				if kind == "rule" {
					if entry, isStaged := stagedByName[name]; isStaged {
						if frozen == nil || normalizedStringField(frozen, "type") != "file" {
							return nil, ErrResource
						}
						count := entry.RuleCount
						value.PreparedPayloadCount = &count
						inventory.Providers = append(inventory.Providers, value)
						continue
					}
				}
				if frozen == nil || normalizedStringField(frozen, "type") != "inline" {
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
	geoRequests := []ResourceRequest{}
	for _, request := range sourcePlan.Resources {
		if request.Kind == "geodata" {
			geoRequests = append(geoRequests, request)
		}
	}
	if prepared != nil {
		geoRequests, err = geoResourceRequests(compiled, prepared)
		if err != nil {
			return nil, err
		}
	}
	sourceMarker, err := decodeGeoManifest(source)
	if err != nil {
		return nil, err
	}
	for _, request := range geoRequests {
		format := "dat"
		if request.Name == "mmdb" || request.Name == "asn" {
			format = "mmdb"
		}
		sourceType := "http"
		if sourceMarker != nil {
			sourceType = "file"
		}
		inventory.Providers = append(inventory.Providers, ResourceDescriptor{ID: request.Filename, Kind: "geodata", Name: geoCanonicalNames[request.Name], SourceType: sourceType, Format: format, Behavior: ""})
	}
	if len(inventory.Providers) > MaxResourceCount {
		return nil, ErrConfigurationLimit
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
