package corebridge

import (
	"encoding/json"
	"strings"
	"testing"

	"go.yaml.in/yaml/v3"
)

func frozenRuleFixture(t *testing.T, behavior string, values []any) []byte {
	t.Helper()
	encoded, err := yaml.Marshal(map[string]any{"rule-providers": map[string]any{"rules": map[string]any{"type": "inline", "behavior": behavior, "payload": values}}, "rules": []string{"MATCH,DIRECT"}})
	if err != nil {
		t.Fatal(err)
	}
	return encoded
}
func readFrozenRules(t *testing.T, source []byte, query ResourceRuleQuery) ResourceRuleReply {
	t.Helper()
	encoded, err := ReadResourceRules(source, query)
	if err != nil {
		t.Fatal(err)
	}
	if len(encoded) > MaxResourceRuleReply {
		t.Fatal("reply exceeds budget")
	}
	var reply ResourceRuleReply
	if json.Unmarshal(encoded, &reply) != nil {
		t.Fatal("invalid reply")
	}
	return reply
}
func TestFrozenResourceRulesSearchOrderPaginationAndBehaviors(t *testing.T) {
	for _, behavior := range []string{"domain", "ipcidr", "classical"} {
		source := frozenRuleFixture(t, behavior, []any{"FIRST.example.test", "second.example.test", "FIRST.example.test", "最後.example.test"})
		query := ResourceRuleQuery{Action: "list", ProviderID: resourceFilename("rule", "rules"), Query: "first", Limit: 1}
		page := readFrozenRules(t, source, query).Page
		if page.Total != 2 || page.MemberTotal != 4 || len(page.Items) != 1 || page.Items[0].Index != 0 || page.NextOffset == nil || *page.NextOffset != 1 {
			t.Fatal(page)
		}
		query.Offset = *page.NextOffset
		page = readFrozenRules(t, source, query).Page
		if len(page.Items) != 1 || page.Items[0].Index != 2 || page.NextOffset != nil {
			t.Fatal(page)
		}
		query.Query = "absent"
		query.Offset = 0
		page = readFrozenRules(t, source, query).Page
		if page.Total != 0 || page.Items == nil || len(page.Items) != 0 {
			t.Fatal("empty must be explicit", page)
		}
	}
}
func TestFrozenResourceRuleFullUTF8TextAndDisplayControls(t *testing.T) {
	full := strings.Repeat("域", 500) + "\u202e" + strings.Repeat("x", 2000)
	source := frozenRuleFixture(t, "domain", []any{full, ""})
	query := ResourceRuleQuery{Action: "list", ProviderID: resourceFilename("rule", "rules"), Limit: 16}
	summary := readFrozenRules(t, source, query).Page.Items[0]
	if !summary.Truncated || summary.TotalBytes != len(full) || len(summary.Preview) > 256 {
		t.Fatal(summary)
	}
	index := 0
	query = ResourceRuleQuery{Action: "text", ProviderID: query.ProviderID, MemberIndex: &index}
	var joined strings.Builder
	for {
		text := readFrozenRules(t, source, query).Text
		joined.WriteString(text.Text)
		if text.NextOffset == nil {
			break
		}
		query.Offset = *text.NextOffset
	}
	if joined.String() != full {
		t.Fatal("UTF-8 text lost")
	}
	query.Offset = 1
	if _, err := ReadResourceRules(source, query); err == nil {
		t.Fatal("split UTF8 accepted")
	}
	index = 1
	query.Offset = 0
	text := readFrozenRules(t, source, query).Text
	if text.Text != "" || text.TotalBytes != 0 || text.NextOffset != nil {
		t.Fatal(text)
	}
}
func TestFrozenResourceRulesRejectUnfrozenMalformedAndInvalidQueries(t *testing.T) {
	source := frozenRuleFixture(t, "domain", []any{"one"})
	valid := ResourceRuleQuery{Action: "list", ProviderID: resourceFilename("rule", "rules"), Limit: 16}
	for _, q := range []ResourceRuleQuery{{}, {Action: "list", ProviderID: valid.ProviderID, Limit: 33}, {Action: "list", ProviderID: valid.ProviderID, Limit: 1, Offset: -1}, {Action: "list", ProviderID: valid.ProviderID, Limit: 1, Offset: 2}, {Action: "list", ProviderID: valid.ProviderID, Limit: 1, Query: "\u202e"}, {Action: "list", ProviderID: resourceFilename("proxy", "rules"), Limit: 1}} {
		if _, err := ReadResourceRules(source, q); err == nil {
			t.Fatal("invalid request accepted")
		}
	}
	for _, body := range [][]byte{[]byte("rule-providers: {rules: {type: http, behavior: domain, url: https://example.invalid/private?token=secret}}\nrules: ['MATCH,DIRECT']"), frozenRuleFixture(t, "domain", []any{17}), frozenRuleFixture(t, "invalid", []any{"one"})} {
		if _, err := ReadResourceRules(body, valid); err == nil {
			t.Fatal("unfrozen/malformed payload accepted")
		}
	}
}
