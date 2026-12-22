package corebridge

import (
	"encoding/json"
	"strings"
	"unicode"
	"unicode/utf8"
)

const MaxResourceRuleReply = 16 * 1024

type ResourceRuleQuery struct {
	Action      string `json:"action"`
	ProviderID  string `json:"providerID"`
	Query       string `json:"query"`
	Offset      int    `json:"offset"`
	Limit       int    `json:"limit"`
	MemberIndex *int   `json:"memberIndex,omitempty"`
}
type ResourceRuleMember struct {
	Index      int    `json:"index"`
	Preview    string `json:"preview"`
	Truncated  bool   `json:"truncated"`
	TotalBytes int    `json:"totalBytes"`
}
type ResourceRulePage struct {
	Items       []ResourceRuleMember `json:"items"`
	Total       int                  `json:"total"`
	MemberTotal int                  `json:"memberTotal"`
	NextOffset  *int                 `json:"nextOffset,omitempty"`
}
type ResourceRuleText struct {
	MemberIndex int    `json:"memberIndex"`
	Offset      int    `json:"offset"`
	TotalBytes  int    `json:"totalBytes"`
	Text        string `json:"text"`
	NextOffset  *int   `json:"nextOffset,omitempty"`
}
type ResourceRuleReply struct {
	SchemaVersion int               `json:"schemaVersion"`
	ProviderID    string            `json:"providerID"`
	Page          *ResourceRulePage `json:"page,omitempty"`
	Text          *ResourceRuleText `json:"text,omitempty"`
}

func (q ResourceRuleQuery) valid() bool {
	if len(q.ProviderID) != 68 || q.Offset < 0 || len(q.Query) > 256 || !utf8.ValidString(q.Query) {
		return false
	}
	for _, scalar := range q.Query {
		if unicode.IsControl(scalar) || unicode.Is(unicode.Cf, scalar) {
			return false
		}
	}
	switch q.Action {
	case "list":
		return q.MemberIndex == nil && q.Limit >= 1 && q.Limit <= 32 && q.Offset <= 100000
	case "text":
		return q.Query == "" && q.Limit == 0 && q.MemberIndex != nil && *q.MemberIndex >= 0 && q.Offset <= MaxConfigurationSize
	}
	return false
}

// 只读取已冻结的规则载荷；不构造 provider、不匹配流量，也不下载资源。
func ReadResourceRules(compiled []byte, query ResourceRuleQuery) ([]byte, error) {
	if !query.valid() {
		return nil, ErrResource
	}
	raw, err := readRawConfiguration(compiled)
	if err != nil {
		return nil, err
	}
	if len(raw.RuleProvider)+len(raw.ProxyProvider) > MaxResourceCount {
		return nil, ErrConfigurationLimit
	}
	var payload []any
	found := false
	for name, mapping := range raw.RuleProvider {
		if resourceFilename("rule", name) != query.ProviderID {
			continue
		}
		if normalizedStringField(mapping, "type") != "inline" {
			return nil, ErrResourceUnsupported
		}
		behavior := normalizedStringField(mapping, "behavior")
		if behavior != "domain" && behavior != "ipcidr" && behavior != "classical" {
			return nil, ErrResource
		}
		payload, found = mapping["payload"].([]any)
		if !found {
			return nil, ErrResource
		}
		break
	}
	if !found {
		return nil, ErrResource
	}
	values := make([]string, len(payload))
	for index, item := range payload {
		value, ok := item.(string)
		if !ok || !utf8.ValidString(value) {
			return nil, ErrResource
		}
		values[index] = value
	}
	reply := ResourceRuleReply{SchemaVersion: 1, ProviderID: query.ProviderID}
	if query.Action == "list" {
		page := &ResourceRulePage{Items: []ResourceRuleMember{}, MemberTotal: len(values)}
		needle := strings.ToLower(query.Query)
		for index, value := range values {
			if !strings.Contains(strings.ToLower(value), needle) {
				continue
			}
			position := page.Total
			page.Total++
			if position < query.Offset || page.NextOffset != nil {
				continue
			}
			if len(page.Items) == query.Limit {
				next := query.Offset + len(page.Items)
				page.NextOffset = &next
				continue
			}
			member := ResourceRuleMember{Index: index, TotalBytes: len(value)}
			member.Preview = rulePreview(value, &member.Truncated)
			page.Items = append(page.Items, member)
		}
		if query.Offset > page.Total {
			return nil, ErrResource
		}
		reply.Page = page
	} else {
		if *query.MemberIndex >= len(values) {
			return nil, ErrResource
		}
		value := values[*query.MemberIndex]
		start := query.Offset
		if start > len(value) || (start < len(value) && !utf8.RuneStart(value[start])) {
			return nil, ErrResource
		}
		end := start + min(1024, len(value)-start)
		for end < len(value) && !utf8.RuneStart(value[end]) {
			end--
		}
		text := &ResourceRuleText{MemberIndex: *query.MemberIndex, Offset: start, TotalBytes: len(value), Text: value[start:end]}
		if end < len(value) {
			text.NextOffset = &end
		}
		reply.Text = text
	}
	encoded, err := json.Marshal(reply)
	if err != nil {
		return nil, ErrResource
	}
	if len(encoded) > MaxResourceRuleReply {
		return nil, ErrConfigurationLimit
	}
	return encoded, nil
}
