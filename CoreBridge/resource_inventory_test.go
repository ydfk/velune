package corebridge

import (
	"encoding/json"
	"strings"
	"testing"
)

func TestResourceInventoryIncludesInlineAndExternalWithoutSensitiveFields(t *testing.T) {
	source := []byte("proxy-providers:\n nodes:\n  type: http\n  url: https://example.invalid/private-path?token=credential-secret\n  header: {Authorization: ['Bearer header-secret']}\nrule-providers:\n ads:\n  type: inline\n  behavior: domain\n  payload: ['+.inline.velune.test']\n work:\n  type: file\n  behavior: classical\n  format: text\n  path: local-private-path.txt\nrules: ['MATCH,DIRECT']\n")
	encoded, err := DescribeResources(source, nil)
	if err != nil {
		t.Fatal(err)
	}
	for _, secret := range []string{"credential-secret", "header-secret", "private-path", "Authorization", "url", "headers", "path"} {
		if strings.Contains(string(encoded), secret) {
			t.Fatal("sensitive fields in resource metadata", secret)
		}
	}
	var inventory ResourceInventory
	if err := json.Unmarshal(encoded, &inventory); err != nil {
		t.Fatal(err)
	}
	if len(inventory.Providers) != 3 || inventory.Providers[0].Kind != "proxy" || inventory.Providers[1].Name != "ads" || inventory.Providers[2].SourceType != "file" {
		t.Fatal(inventory)
	}
	if inventory.Providers[1].DeclaredInlineCount == nil || *inventory.Providers[1].DeclaredInlineCount != 1 || inventory.Providers[0].PreparedPayloadCount != nil {
		t.Fatal("invented counts")
	}
}
func TestResourceInventoryFrozenCountsRequireMatchingInlineProviders(t *testing.T) {
	source := []byte("rule-providers:\n a: {type: http, behavior: domain, url: https://example.invalid/rules}\nrules: ['RULE-SET,a,DIRECT', 'MATCH,DIRECT']\n")
	compiled := []byte("rule-providers:\n a: {type: inline, behavior: domain, payload: ['+.one.test', '+.two.test']}\nrules: ['RULE-SET,a,DIRECT', 'MATCH,DIRECT']\n")
	encoded, err := DescribeResources(source, compiled)
	if err != nil {
		t.Fatal(err)
	}
	var inventory ResourceInventory
	json.Unmarshal(encoded, &inventory)
	if count := inventory.Providers[0].PreparedPayloadCount; count == nil || *count != 2 {
		t.Fatal("frozen count missing")
	}
	if _, err := DescribeResources(source, []byte("rules: ['MATCH,DIRECT']")); err == nil {
		t.Fatal("mismatched frozen source accepted")
	}
	if _, err := DescribeResources(source, source); err == nil {
		t.Fatal("unfrozen external resource accepted")
	}
}
