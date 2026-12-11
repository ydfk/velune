package corebridge

import (
	"encoding/json"
	"sort"
	"strings"
	"unicode"
	"unicode/utf8"

	C "github.com/metacubex/mihomo/constant"
	"github.com/metacubex/mihomo/tunnel"
)

// 主规则为 0，子规则按名称的稳定字节顺序编号；运行期间配置数组不被本界面修改。
func (r *Runtime) ruleNames() []string {
	names := make([]string, 0, len(r.configuration.SubRules))
	for name := range r.configuration.SubRules {
		names = append(names, name)
	}
	sort.Strings(names)
	return append([]string{""}, names...)
}
func rulePreview(value string, truncated *bool) string {
	var output strings.Builder
	for _, scalar := range value {
		if unicode.IsControl(scalar) || unicode.Is(unicode.Cf, scalar) || scalar == utf8.RuneError {
			scalar = '\uFFFD'
			*truncated = true
		}
		if output.Len()+utf8.RuneLen(scalar) > 256 {
			*truncated = true
			break
		}
		output.WriteRune(scalar)
	}
	return output.String()
}
func (r *Runtime) ruleScope(id int, names []string) (RuleScopeSummary, []C.Rule, bool) {
	if id < 0 || id >= len(names) {
		return RuleScopeSummary{}, nil, false
	}
	rules := r.configuration.Rules
	if id > 0 {
		rules = r.configuration.SubRules[names[id]]
	}
	value := RuleScopeSummary{ID: id, RuleCount: len(rules)}
	value.Name = rulePreview(names[id], &value.Truncated)
	return value, rules, true
}
func (r *Runtime) ruleScopes(request ControlRequest) ControlReply {
	names := r.ruleNames()
	page := &RuleScopePage{Items: []RuleScopeSummary{}, ScopeTotal: len(names)}
	bytesUsed := 0
	for id, name := range names {
		// 搜索子规则时保留主规则入口，不把没有匹配的子规则说成没有主规则。
		if id != 0 && !matchesControlQuery(name, request.Query) {
			continue
		}
		position := page.Total
		page.Total++
		if position < request.Offset || page.NextOffset != nil {
			continue
		}
		value, _, _ := r.ruleScope(id, names)
		encoded, _ := json.Marshal(value)
		if len(page.Items) == controlLimit(request) || bytesUsed+len(encoded) > 9000 {
			next := request.Offset + len(page.Items)
			page.NextOffset = &next
			continue
		}
		page.Items = append(page.Items, value)
		bytesUsed += len(encoded)
	}
	if request.Offset > page.Total {
		return controlFailure("invalidRequest")
	}
	return ControlReply{RuleScopes: page}
}
func (r *Runtime) rules(request ControlRequest) ControlReply {
	names := r.ruleNames()
	scope, rules, ok := r.ruleScope(request.RuleScope, names)
	if !ok {
		return controlFailure("notFound")
	}
	page := &RulePage{Scope: scope, Items: []RuleSummary{}, Mode: tunnel.Mode().String()}
	bytesUsed := 0
	for index, rule := range rules {
		if !matchesControlQuery(rule.RuleType().String()+" "+rule.Payload()+" "+rule.Adapter(), request.Query) {
			continue
		}
		position := page.Total
		page.Total++
		if position < request.Offset || page.NextOffset != nil {
			continue
		}
		value := RuleSummary{Index: index, Type: rule.RuleType().String()}
		value.Payload = rulePreview(rule.Payload(), &value.Truncated)
		value.Target = rulePreview(rule.Adapter(), &value.Truncated)
		if wrapper, ok := rule.(C.RuleWrapper); ok {
			disabled, hits := wrapper.IsDisabled(), wrapper.HitCount()
			value.Disabled = &disabled
			value.HitCount = &hits
		}
		if rule.RuleType() == C.SubRules {
			id := sort.SearchStrings(names[1:], rule.Adapter()) + 1
			if id < len(names) && names[id] == rule.Adapter() {
				value.SubScopeID = &id
			}
		}
		encoded, _ := json.Marshal(value)
		if len(page.Items) == controlLimit(request) || bytesUsed+len(encoded) > 9000 {
			if len(page.Items) == 0 {
				return controlFailure("tooLarge")
			}
			next := request.Offset + len(page.Items)
			page.NextOffset = &next
			continue
		}
		page.Items = append(page.Items, value)
		bytesUsed += len(encoded)
	}
	if request.Offset > page.Total {
		return controlFailure("invalidRequest")
	}
	return ControlReply{Rules: page}
}
func (r *Runtime) ruleText(request ControlRequest) ControlReply {
	names := r.ruleNames()
	_, rules, ok := r.ruleScope(request.RuleScope, names)
	if !ok {
		return controlFailure("notFound")
	}
	text := names[request.RuleScope]
	if request.RuleField != "scopeName" {
		if request.RuleIndex == nil || *request.RuleIndex >= len(rules) {
			return controlFailure("notFound")
		}
		rule := rules[*request.RuleIndex]
		if request.RuleField == "payload" {
			text = rule.Payload()
		} else {
			text = rule.Adapter()
		}
	}
	start := request.Offset
	if start > len(text) || (start < len(text) && !utf8.RuneStart(text[start])) {
		return controlFailure("invalidRequest")
	}
	end := start + min(1024, len(text)-start)
	for end < len(text) && !utf8.RuneStart(text[end]) {
		end--
	}
	if !utf8.ValidString(text[start:end]) {
		return controlFailure("operationFailed")
	}
	page := &RuleTextPage{ScopeID: request.RuleScope, RuleIndex: request.RuleIndex, Field: request.RuleField, Offset: start, TotalBytes: len(text), Text: text[start:end]}
	if end < len(text) {
		page.NextOffset = &end
	}
	return ControlReply{RuleText: page}
}
