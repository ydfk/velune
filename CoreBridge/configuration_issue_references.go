package corebridge

import (
	"github.com/metacubex/mihomo/adapter/outboundgroup"
	"github.com/metacubex/mihomo/common/structure"
	"github.com/metacubex/mihomo/config"
	RC "github.com/metacubex/mihomo/rules/common"
	"go.yaml.in/yaml/v3"
)

func explainSourceReferences(base ConfigurationIssue, content []byte, root *yaml.Node, raw *config.RawConfig) ConfigurationIssue {
	known := map[string]bool{"DIRECT": true, "REJECT": true, "REJECT-DROP": true, "COMPATIBLE": true, "PASS": true, "PASS-RULE": true}
	seen := map[string]bool{}
	for name := range known {
		seen[name] = true
	}
	for _, section := range []struct {
		key    string
		values []map[string]any
	}{
		{"proxies", raw.Proxy}, {"proxy-groups", raw.ProxyGroup},
	} {
		for index, mapping := range section.values {
			name, ok := mapping["name"].(string)
			if !ok || name == "" {
				return base
			}
			if seen[name] {
				return issueAt(base, content, "duplicateName", section.key, &index, yamlItem(yamlValue(root, section.key), index))
			}
			known[name], seen[name] = true, true
		}
	}
	known["GLOBAL"] = true
	groups := yamlValue(root, "proxy-groups")
	for index, group := range raw.ProxyGroup {
		decoder := structure.NewDecoder(structure.Option{TagName: "group", WeaklyTypedInput: true})
		option := outboundgroup.GroupCommonOption{Lazy: true}
		if decoder.Decode(group, &option) != nil {
			return base
		}
		for _, name := range option.Proxies {
			if !known[name] {
				return issueAt(base, content, "missingReference", "proxy-groups", &index, yamlItem(groups, index))
			}
		}
		// 包含全部资源时，内核会覆盖手写 use；诊断不得检查已被覆盖的列表。
		if !option.IncludeAll && !option.IncludeAllProviders {
			for _, name := range option.Use {
				if _, exists := raw.ProxyProvider[name]; !exists {
					return issueAt(base, content, "missingReference", "proxy-groups", &index, yamlItem(groups, index))
				}
			}
		}
	}
	// 使用内核相同的规则拆分接口，仅检查明确的目标与规则资源引用。
	for index, line := range raw.Rule {
		kind, payload, target, _ := RC.ParseRulePayload(line, true)
		node := yamlItem(yamlValue(root, "rules"), index)
		if target == "" {
			return issueAt(base, content, "ruleSyntax", "rules", &index, node)
		}
		if kind == "SUB-RULE" {
			if _, exists := raw.SubRules[target]; !exists {
				return issueAt(base, content, "missingReference", "rules", &index, node)
			}
		} else if !known[target] {
			return issueAt(base, content, "missingReference", "rules", &index, node)
		}
		if kind == "RULE-SET" {
			if _, exists := raw.RuleProvider[payload]; !exists {
				return issueAt(base, content, "missingReference", "rules", &index, node)
			}
		}
	}
	return base
}
