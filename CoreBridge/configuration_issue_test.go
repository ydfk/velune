package corebridge

import (
	"bytes"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"testing"
)

func TestSourceIssueUsesActualParserLineWithoutLeakingInput(t *testing.T) {
	source := []byte("mode: rule\nrules: [\nsecret: synthetic-private-marker\n")
	issue := ExplainConfigurationFailure(source)
	if issue.Code != "yamlSyntax" || issue.Position == nil || issue.Position.Line < 1 || issue.Position.Column != nil {
		t.Fatalf("unexpected safe issue: %+v", issue)
	}
	encoded, _ := json.Marshal(issue)
	if bytes.Contains(encoded, []byte("synthetic-private-marker")) || bytes.Contains(encoded, []byte("secret")) {
		t.Fatal("source leaked")
	}
}
func TestSourceIssueFindsOriginalEntryDespiteCommentsAndUnicode(t *testing.T) {
	source := []byte("# 合成资料\nmode: rule\nproxy-groups:\n - {name: Choice, type: select, proxies: [Missing-private]}\nrules: ['MATCH,DIRECT']\n")
	issue := ExplainConfigurationFailure(source)
	if issue.Code != "missingReference" || issue.Section != "proxy-groups" || issue.Index == nil || *issue.Index != 0 || issue.Position == nil || issue.Position.Line != 4 || *issue.Position.Column != 4 {
		t.Fatalf("wrong source position: %+v", issue)
	}
	encoded, _ := json.Marshal(issue)
	if bytes.Contains(encoded, []byte("Missing-private")) || bytes.Contains(encoded, []byte("Choice")) {
		t.Fatal("dynamic names leaked")
	}
}
func TestSourceIssueFindsRulesAndDuplicateNames(t *testing.T) {
	for _, test := range []struct {
		source, code, section string
		line                  int
	}{
		{"# original\nrules:\n - DOMAIN,example.invalid,Missing\n", "missingReference", "rules", 3},
		{"rules:\n - RULE-SET,Missing,DIRECT\n", "missingReference", "rules", 2},
		{"rules:\n - SUB-RULE,(DOMAIN,example.invalid),Missing\n", "missingReference", "rules", 2},
		{"rules:\n - INVALID\n", "ruleSyntax", "rules", 2},
		{"proxies:\n - {name: A, type: direct}\n - {name: A, type: direct}\n", "duplicateName", "proxies", 3},
		{"proxy-groups:\n - {name: Choice, type: select, use: [Missing]}\n", "missingReference", "proxy-groups", 2},
	} {
		issue := ExplainConfigurationFailure([]byte(test.source))
		if issue.Code != test.code || issue.Section != test.section || issue.Position == nil || issue.Position.Line != test.line {
			t.Fatalf("wrong issue: %+v", issue)
		}
		if _, err := ValidateConfiguration([]byte(test.source), t.TempDir()); err == nil {
			t.Fatal("independent core accepted supposedly invalid source")
		}
	}
}
func TestSourceIssueHasNoInventedLocationForOtherCoreFailures(t *testing.T) {
	for _, source := range []string{"rules: ['MATCH,DIRECT']\n", "proxies: [{name: A, type: unknown-protocol, password: synthetic-private-marker}]\n", "dns: {enable: true, nameserver: []}\n"} {
		issue := ExplainConfigurationFailure([]byte(source))
		if issue.Code != "coreRejected" || issue.Position != nil || issue.Index != nil {
			t.Fatalf("invented position: %+v", issue)
		}
	}
}
func TestSourceIssueRejectsStructureTypeMultipleDocumentsAndExpansion(t *testing.T) {
	for _, test := range []struct{ source, code string }{
		{"[]", "yamlStructure"}, {"mode: [bad]", "yamlType"},
		{"rules: []\n---\nrules: []\n", "multipleDocuments"},
		{"a: &a [*a]\n", "yamlLimit"},
		{"a: 1\na: 2\n", "yamlType"},
		{string([]byte{0xff}), "encoding"},
	} {
		issue := ExplainConfigurationFailure([]byte(test.source))
		if issue.Code != test.code {
			t.Fatalf("wanted %s, got %+v", test.code, issue)
		}
	}
	issue := ExplainConfigurationFailure(bytes.Repeat([]byte(" "), MaxConfigurationSize+1))
	if issue.Code != "inputLimit" || issue.Position != nil {
		t.Fatal("invalid limit report")
	}
}
func TestSourceIssueHandlesAliasReferencesAndCRLF(t *testing.T) {
	source := []byte("a: &a\r\n  name: Choice\r\n  type: select\r\n  proxies: [Missing]\r\nproxy-groups:\r\n  - *a\r\n")
	issue := ExplainConfigurationFailure(source)
	if issue.Code != "missingReference" || issue.Position == nil || issue.Position.Line != 6 {
		t.Fatalf("expected alias use position: %+v", issue)
	}
}

func TestSourceIssueParallelReportsRemainSourceBound(t *testing.T) {
	for index := 0; index < 64; index++ {
		t.Run(fmt.Sprint(index), func(t *testing.T) {
			t.Parallel()
			source := []byte(fmt.Sprintf("# request %d\nmode: rule\nrules:\n - MATCH,Missing-private\n", index))
			issue := ExplainConfigurationFailure(source)
			digest := sha256.Sum256(source)
			if issue.SourceSHA256 != hex.EncodeToString(digest[:]) || issue.Position == nil || issue.Position.Line != 4 {
				t.Fatal("cross-request issue")
			}
		})
	}
}

func TestSourceIssueHonorsProviderListOverrideAndWeakBooleanDecoding(t *testing.T) {
	for _, flag := range []string{"include-all: true", "include-all-providers: true", "include-all-providers: 1"} {
		source := []byte("proxy-groups:\n - {name: Choice, type: select, proxies: [DIRECT], use: [Missing], " + flag + "}\nrules: ['MATCH,DIRECT']\n")
		if _, err := ValidateConfiguration(source, t.TempDir()); err != nil {
			t.Fatalf("core did not override use: %v", err)
		}
		issue := ExplainConfigurationFailure(source)
		if issue.Code != "coreRejected" || issue.Position != nil {
			t.Fatal("diagnosed ignored provider reference")
		}
		failing := append(append([]byte{}, source...), []byte("dns: {enable: true, nameserver: []}\n")...)
		if _, err := ValidateConfiguration(failing, t.TempDir()); err == nil {
			t.Fatal("independent DNS error missing")
		}
		if issue := ExplainConfigurationFailure(failing); issue.Code != "coreRejected" || issue.Position != nil {
			t.Fatal("mislocated independent failure to ignored use")
		}
	}
}
