package corebridge

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync/atomic"
	"testing"
)

func TestCatalogUsesPreparedProviderMembersWithoutSecretsOrHealthRequests(t *testing.T) {
	var requests atomic.Int32
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) { requests.Add(1); w.WriteHeader(204) }))
	defer server.Close()
	content := []byte(fmt.Sprintf("mode: global\nproxy-providers:\n  Airport:\n    type: inline\n    payload:\n      - {name: from-provider, type: ss, server: 127.0.0.1, port: 9, cipher: aes-128-gcm, password: catalog-private-password}\nproxy-groups:\n  - name: Automatic\n    type: url-test\n    use: [Airport]\n    url: %s/automatic\n    interval: 1\n  - name: Choice\n    type: select\n    use: [Airport]\n    url: %s/private-token\n    health-check: {enable: true, interval: 1}\nrules: [\"MATCH,Choice\"]\n", server.URL, server.URL))
	encoded, err := BuildNodeCatalog(content, t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	if bytes.Contains(encoded, []byte("catalog-private-password")) || bytes.Contains(encoded, []byte("127.0.0.1")) || bytes.Contains(encoded, []byte("private-token")) {
		t.Fatal("catalog leaked configuration values")
	}
	var catalog NodeCatalog
	if json.Unmarshal(encoded, &catalog) != nil || catalog.Mode != "global" {
		t.Fatal("invalid catalog")
	}
	found := false
	for _, group := range catalog.Groups {
		if group.Name == "Choice" {
			found = group.Selectable && len(group.Members) == 1 && group.Members[0].Name == "from-provider"
		}
	}
	if !found {
		t.Fatal("prepared provider member missing")
	}
	if requests.Load() != 0 {
		t.Fatal("catalog started a health request")
	}
	if activeRuntime != nil {
		t.Fatal("catalog left an active runtime")
	}
}

func TestCatalogRefusesActiveCoreWithoutChangingMode(t *testing.T) {
	content := []byte("mode: direct\nrules: [\"MATCH,DIRECT\"]\n")
	runtime, err := StartRuntime(content, t.TempDir(), "")
	if err != nil {
		t.Fatal(err)
	}
	defer runtime.Stop()
	if _, err := BuildNodeCatalog(content, t.TempDir()); !errors.Is(err, ErrAlreadyRunning) {
		t.Fatal("live runtime should be isolated")
	}
	if runtime.Command(ControlRequest{Command: "mode"}).Mode != "direct" {
		t.Fatal("catalog changed live mode")
	}
}

func TestCatalogRequiresPreparedInputsAndBoundsGroupCount(t *testing.T) {
	external := []byte("proxy-providers:\n  Airport: {type: http, url: https://fixture.invalid/private}\nrules: [\"MATCH,DIRECT\"]\n")
	if _, err := BuildNodeCatalog(external, t.TempDir()); !errors.Is(err, ErrProviderPrototype) {
		t.Fatal("unprepared provider accepted")
	}
	var content strings.Builder
	content.WriteString("proxy-groups:\n")
	for index := 0; index < MaxCatalogGroups+1; index++ {
		fmt.Fprintf(&content, "  - {name: G%03d, type: select, proxies: [DIRECT]}\n", index)
	}
	content.WriteString("rules: [\"MATCH,DIRECT\"]\n")
	if _, err := BuildNodeCatalog([]byte(content.String()), t.TempDir()); !errors.Is(err, ErrConfigurationLimit) {
		t.Fatal("catalog group budget not enforced")
	}
	if _, err := BuildNodeCatalog([]byte("rules: []"), "relative"); err == nil {
		t.Fatal("relative workspace accepted")
	}
}
