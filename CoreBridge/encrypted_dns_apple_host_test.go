//go:build velune_apple_dns_fixture

package corebridge

import (
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"os"
	"path/filepath"
	"testing"
	"time"
)

// 仅用于显式启动的 Apple ABI 夹具宿主，不进入普通回归或产品归档。
func TestEncryptedDNSAppleFixtureHost(t *testing.T) {
	path := os.Getenv("VELUNE_APPLE_DNS_FIXTURE_PATH")
	if !filepath.IsAbs(path) {
		t.Fatal("explicit absolute fixture path required")
	}
	nonce := make([]byte, 16)
	if _, err := rand.Read(nonce); err != nil {
		t.Fatal(err)
	}
	runID := hex.EncodeToString(nonce)
	fixtures := []*encryptedDNSFixture{}
	cases := []map[string]any{}
	for _, variant := range []string{"dot", "doh-h2", "doh-h3", "doq"} {
		fixture := newEncryptedDNSFixture(t, variant, false, true)
		fixture.start(t)
		fixtures = append(fixtures, fixture)
		cases = append(cases, map[string]any{"name": variant, "source": fixture.source(t, true)})
	}
	manifest, err := json.Marshal(map[string]any{"schemaVersion": 1, "runID": runID, "cases": cases})
	if err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(path+".new", manifest, 0600); err != nil {
		t.Fatal(err)
	}
	if err := os.Rename(path+".new", path); err != nil {
		t.Fatal(err)
	}
	ticker := time.NewTicker(100 * time.Millisecond)
	defer ticker.Stop()
	expiry := time.NewTimer(180 * time.Second)
	defer expiry.Stop()
	for {
		select {
		case <-expiry.C:
			t.Fatal("Apple fixture lease expired without a verified receipt")
		case <-ticker.C:
			receipt, err := os.ReadFile(path + ".done")
			if err != nil {
				continue
			}
			if string(receipt) == runID+":cancel" {
				t.Skip("explicitly cancelled Apple fixture host")
			}
			if string(receipt) != runID {
				continue
			}
			for _, fixture := range fixtures {
				if fixture.requests.Load() < 1 || fixture.invalidWire.Load() {
					t.Fatal("Apple probe did not exercise every controlled protocol")
				}
			}
			return
		}
	}
}
