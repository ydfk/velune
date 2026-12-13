package corebridge

import (
	"encoding/json"
	"sort"

	"github.com/metacubex/mihomo/adapter/outboundgroup"
)

const MaxCatalogSize = 2 * 1024 * 1024
const MaxCatalogGroups = 256
const MaxCatalogMembers = 16384

type CatalogGroup struct {
	Name             string          `json:"name"`
	Type             string          `json:"type"`
	DefaultSelection string          `json:"defaultSelection"`
	Selectable       bool            `json:"selectable"`
	Hidden           bool            `json:"hidden"`
	Members          []MemberSummary `json:"members"`
}

type NodeCatalog struct {
	SchemaVersion int            `json:"schemaVersion"`
	Mode          string         `json:"mode"`
	Groups        []CatalogGroup `json:"groups"`
}

// 只解析已冻结资源的配置，不应用 executor、不启动隧道或测速任务。
func BuildNodeCatalog(content []byte, directory string) ([]byte, error) {
	coreMu.Lock()
	defer coreMu.Unlock()
	if activeRuntime != nil {
		return nil, ErrAlreadyRunning
	}
	parsed, scope, _, err := prepareConfiguration(content, directory, "")
	defer scope.close()
	if err != nil {
		return nil, err
	}
	defer closeConfiguration(parsed)
	catalog := NodeCatalog{SchemaVersion: 1, Mode: parsed.General.Mode.String(), Groups: []CatalogGroup{}}
	names := []string{}
	for name, proxy := range parsed.Proxies {
		if _, ok := proxy.Adapter().(outboundgroup.ProxyGroup); ok {
			names = append(names, name)
		}
	}
	if len(names) > MaxCatalogGroups {
		return nil, ErrConfigurationLimit
	}
	sort.Strings(names)
	total := 0
	for _, name := range names {
		group := parsed.Proxies[name].Adapter().(outboundgroup.ProxyGroup)
		summary := summarizeGroup(group)
		if !validControlName(summary.Name) || len(summary.Selected) > 512 {
			return nil, ErrConfigurationLimit
		}
		members := group.Proxies()
		if len(members) > 4096 || len(members) > MaxCatalogMembers-total {
			return nil, ErrConfigurationLimit
		}
		total += len(members)
		entry := CatalogGroup{Name: summary.Name, Type: summary.Type, DefaultSelection: summary.Selected,
			Selectable: summary.Selectable, Hidden: summary.Hidden, Members: []MemberSummary{}}
		for _, member := range members {
			if !validControlName(member.Name()) {
				return nil, ErrConfigurationLimit
			}
			_, isGroup := member.Adapter().(outboundgroup.ProxyGroup)
			entry.Members = append(entry.Members, MemberSummary{Name: member.Name(), Type: member.Type().String(),
				IsGroup: isGroup, SupportsUDP: member.SupportUDP()})
		}
		catalog.Groups = append(catalog.Groups, entry)
	}
	encoded, err := json.Marshal(catalog)
	if err != nil {
		return nil, ErrConfiguration
	}
	if len(encoded) > MaxCatalogSize {
		return nil, ErrConfigurationLimit
	}
	return encoded, nil
}
