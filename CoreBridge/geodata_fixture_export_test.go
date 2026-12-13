//go:build velune_geo_fixture_export

package corebridge

import (
	"encoding/json"
	"os"
	"path/filepath"
	"testing"
)

// 只导出合成测试向量；不进入普通测试或产品归档。
func TestExportSyntheticGeoFixtures(t *testing.T) {
	output := os.Getenv("VELUNE_GEO_FIXTURE_OUTPUT")
	if !filepath.IsAbs(output) {
		t.Fatal("explicit absolute fixture output required")
	}
	fixtures := map[string][]byte{}
	for _, name := range []string{"geosite", "geoip", "mmdb", "asn"} {
		fixtures[name] = geoFixture(t, name)
	}
	data, err := json.MarshalIndent(fixtures, "", "  ")
	if err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(output, data, 0600); err != nil {
		t.Fatal(err)
	}
}
