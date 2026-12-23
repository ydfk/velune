package corebridge

import (
	"encoding/json"
	"fmt"
	"math"
	"strings"
	"testing"
	"unicode/utf8"

	C "github.com/metacubex/mihomo/constant"
)

func ruleConfiguration() []byte {
	var source strings.Builder
	source.WriteString("mode: rule\nproxies:\n - {name: hidden-node, type: ss, server: 127.0.0.1, port: 9, cipher: aes-128-gcm, password: credential-secret}\nrule-providers:\n local-domains:\n  type: inline\n  behavior: domain\n  payload: ['+.provider.velune.test']\nsub-rules:\n")
	for i := 0; i < 18; i++ {
		fmt.Fprintf(&source, " sub-%02d: ['MATCH,DIRECT']\n", i)
	}
	source.WriteString("rules:\n")
	for i := 0; i < 70; i++ {
		fmt.Fprintf(&source, " - DOMAIN-SUFFIX,route-%02d.velune.test,DIRECT\n", i)
	}
	fmt.Fprintf(&source, " - DOMAIN-REGEX,%s末尾检索,DIRECT\n", strings.Repeat("长条件", 500))
	source.WriteString(" - RULE-SET,local-domains,DIRECT\n - SUB-RULE,(NETWORK,TCP),sub-00\n - AND,((NETWORK,TCP),(DOMAIN-SUFFIX,logic.velune.test)),DIRECT\n - MATCH,DIRECT\n")
	return []byte(source.String())
}
func TestParsedRulesScopesOrderSearchAndReadOnlyCounters(t *testing.T) {
	r, err := StartRuntime(ruleConfiguration(), t.TempDir(), "")
	if err != nil {
		t.Fatal(err)
	}
	defer r.Stop()
	scopes := []RuleScopeSummary{}
	for offset := 0; ; {
		reply := r.Command(ControlRequest{Command: "ruleScopes", Offset: offset, Limit: 16})
		if reply.RuleScopes == nil || reply.RuleScopes.ScopeTotal != 19 {
			t.Fatal("scope page", reply)
		}
		scopes = append(scopes, reply.RuleScopes.Items...)
		if reply.RuleScopes.NextOffset == nil {
			break
		}
		offset = *reply.RuleScopes.NextOffset
	}
	if len(scopes) != 19 || scopes[0].ID != 0 || scopes[0].RuleCount != 75 || scopes[1].Name != "sub-00" || scopes[18].Name != "sub-17" {
		t.Fatal("scope order", scopes)
	}
	filtered := r.Command(ControlRequest{Command: "ruleScopes", Query: "sub-17"}).RuleScopes
	if filtered == nil || filtered.Total != 2 || filtered.Items[0].ID != 0 || filtered.Items[1].ID != 18 {
		t.Fatal("main must remain discoverable", filtered)
	}
	all := []RuleSummary{}
	for offset := 0; ; {
		page := r.Command(ControlRequest{Command: "rules", Offset: offset, Limit: 32}).Rules
		if page == nil || page.Total != 75 || page.Mode != "rule" {
			t.Fatal("rule page", page)
		}
		all = append(all, page.Items...)
		if page.NextOffset == nil {
			break
		}
		offset = *page.NextOffset
	}
	for index, item := range all {
		if index != item.Index {
			t.Fatal("configuration order changed", all)
		}
	}
	if all[72].Type != "SubRules" || all[72].SubScopeID == nil || *all[72].SubScopeID != 1 || all[74].Type != "Match" {
		t.Fatal("reference lost", all[72:])
	}
	page := r.Command(ControlRequest{Command: "rules", Query: "末尾检索"}).Rules
	if page == nil || len(page.Items) != 1 || page.Items[0].Index != 70 || !page.Items[0].Truncated {
		t.Fatal("search must use full condition", page)
	}
	sub := r.Command(ControlRequest{Command: "rules", RuleScope: 1}).Rules
	if sub == nil || len(sub.Items) != 1 || sub.Items[0].HitCount != nil {
		t.Fatal("subrule statistics must not be invented", sub)
	}
	// 公开规则匹配的纯本地调用，不冒充真实网络；读取不修改禁用状态或计数。
	r.configuration.Rules[0].Match(&C.Metadata{Host: "route-00.velune.test"}, C.RuleMatchHelper{})
	one := r.Command(ControlRequest{Command: "rules", Limit: 1}).Rules.Items[0]
	two := r.Command(ControlRequest{Command: "rules", Limit: 1}).Rules.Items[0]
	if one.HitCount == nil || *one.HitCount != 1 || *two.HitCount != 1 || one.Disabled == nil || *one.Disabled {
		t.Fatal("read changed counters or availability")
	}
	data, _ := json.Marshal(r.Command(ControlRequest{Command: "rules", Limit: 32}))
	if strings.Contains(string(data), "credential-secret") || strings.Contains(string(data), "password") {
		t.Fatal("unrelated configuration escaped")
	}
}
func TestRuleTextTraversesAllUTF8WithoutTruncationAndRejectsBadOffsets(t *testing.T) {
	r, err := StartRuntime(ruleConfiguration(), t.TempDir(), "")
	if err != nil {
		t.Fatal(err)
	}
	defer r.Stop()
	index := 70
	text := ""
	for offset := 0; ; {
		reply := r.Command(ControlRequest{Command: "ruleText", RuleIndex: &index, RuleField: "payload", Offset: offset})
		page := reply.RuleText
		encoded, _ := json.Marshal(reply)
		if page == nil || page.Offset != offset || len(page.Text) > 1024 || !utf8.ValidString(page.Text) || len(encoded) > MaxControlSize {
			t.Fatal("chunk budget", reply)
		}
		text += page.Text
		if page.NextOffset == nil {
			if len(text) != page.TotalBytes {
				t.Fatal("missing tail")
			}
			break
		}
		offset = *page.NextOffset
	}
	if text != r.configuration.Rules[index].Payload() || !strings.HasSuffix(text, "末尾检索") {
		t.Fatal("condition was silently shortened")
	}
	name := r.Command(ControlRequest{Command: "ruleText", RuleScope: 1, RuleField: "scopeName"}).RuleText
	target := r.Command(ControlRequest{Command: "ruleText", RuleIndex: &index, RuleField: "target"}).RuleText
	if name == nil || name.Text != "sub-00" || name.RuleIndex != nil || target == nil || target.Text != "DIRECT" {
		t.Fatal("full name/target field lost")
	}
	for _, offset := range []int{1, math.MaxInt} {
		if reply := r.Command(ControlRequest{Command: "ruleText", RuleIndex: &index, RuleField: "payload", Offset: offset}); reply.Error != "invalidRequest" {
			t.Fatal("invalid offset accepted", reply)
		}
	}
	for _, request := range []ControlRequest{{Command: "rules", RuleScope: -1}, {Command: "ruleText", RuleField: "password", RuleIndex: &index}, {Command: "ruleText", RuleField: "scopeName", RuleIndex: &index}} {
		if r.Command(request).Error != "invalidRequest" {
			t.Fatal("invalid field accepted")
		}
	}
	r.Stop()
	if r.Command(ControlRequest{Command: "rules"}).Error != "notRunning" {
		t.Fatal("retired runtime readable")
	}
}
func TestRulePreviewsBoundUnicodeAndEscapeUnsafeDisplayCharacters(t *testing.T) {
	changed := false
	value := rulePreview(strings.Repeat("长", 85)+"\u202E\x00", &changed)
	if !changed || len(value) > 256 || !utf8.ValidString(value) || strings.ContainsAny(value, "\u202E\x00") {
		t.Fatal("unsafe summary")
	}
	emojiChanged := false
	emoji := "🇭🇰 节点选择 \u200D⚙️"
	if got := rulePreview(emoji, &emojiChanged); emojiChanged || got != emoji {
		t.Fatalf("emoji corrupted: got=%q changed=%v", got, emojiChanged)
	}
}

func TestRuleRegexSearchAndRuleMatch(t *testing.T) {
	configYAML := []byte(`mode: rule
proxies:
  - {name: "🇭🇰 香港-01", type: direct}
proxy-groups:
  - {name: "🚀 节点选择", type: select, proxies: ["🇭🇰 香港节点", "DIRECT"]}
  - {name: "🇭🇰 香港节点", type: select, proxies: ["🇭🇰 香港-01"]}
rules:
  - IP-CIDR,192.0.2.0/24,DIRECT
  - DOMAIN-SUFFIX,example.test,🚀 节点选择
  - DOMAIN-REGEX,^api-\d+\.velune\.test$,🚀 节点选择
  - MATCH,DIRECT
`)
	r, err := StartRuntime(configYAML, t.TempDir(), "")
	if err != nil {
		t.Fatal(err)
	}
	defer r.Stop()

	regexReply := r.Command(ControlRequest{Command: "rules", Query: `^DomainRegex\s+.*api-\\d\+`, QueryRegex: true, Limit: 16})
	if regexReply.Error != "" || regexReply.Rules == nil || regexReply.Rules.Total != 1 || regexReply.Rules.Items[0].Index != 2 {
		t.Fatalf("regex rule search failed: %+v", regexReply)
	}
	if bad := r.Command(ControlRequest{Command: "rules", Query: `[unclosed`, QueryRegex: true}); bad.Error != "invalidRequest" {
		t.Fatalf("expected invalidRequest for bad regex, got %+v", bad)
	}

	domainMatch := r.Command(ControlRequest{Command: "ruleMatch", MatchTarget: "https://sub.example.test/path"})
	if domainMatch.Error != "" || domainMatch.RuleMatch == nil || !domainMatch.RuleMatch.Matched {
		t.Fatalf("domain ruleMatch failed: %+v", domainMatch)
	}
	if domainMatch.RuleMatch.RuleType != "DomainSuffix" || domainMatch.RuleMatch.RuleIndex != 1 {
		t.Fatalf("unexpected domain match: %+v", domainMatch.RuleMatch)
	}
	if strings.Join(domainMatch.RuleMatch.Chains, "->") != "🚀 节点选择->🇭🇰 香港节点->🇭🇰 香港-01" {
		t.Fatalf("unexpected chains: %+v", domainMatch.RuleMatch.Chains)
	}
	if domainMatch.RuleMatch.Note == "" {
		t.Fatal("expected note explaining skipped IP rule without DNS")
	}

	ipMatch := r.Command(ControlRequest{Command: "ruleMatch", MatchTarget: "192.0.2.42:8080"})
	if ipMatch.Error != "" || ipMatch.RuleMatch == nil || !ipMatch.RuleMatch.Matched || ipMatch.RuleMatch.RuleType != "IPCIDR" {
		t.Fatalf("ip ruleMatch failed: %+v", ipMatch)
	}
}
