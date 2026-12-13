//go:build velune_public_geo_fixture

package corebridge

import (
	"os"
	"path/filepath"
	"testing"
)

// 只在显式公共夹具目录下执行，不进入普通回归或产品。
func TestGeoPublishedAssetsFromExplicitDirectory(t *testing.T) {
	directory := os.Getenv("VELUNE_GEO_PUBLIC_FIXTURES")
	if !filepath.IsAbs(directory) {
		t.Fatal("explicit absolute public fixture directory required")
	}
	for _, name := range []string{"geosite.dat", "geoip.dat", "geoip.metadb", "country.mmdb", "GeoLite2-ASN.mmdb"} {
		t.Run(name, func(t *testing.T) {
			data, err := os.ReadFile(filepath.Join(directory, name))
			if err != nil {
				t.Fatal(err)
			}
			var count int
			if name == "geosite.dat" || name == "geoip.dat" {
				count, err = validateGeoProto(data, name == "geosite.dat")
			} else {
				count, err = validateGeoMMDB(data, name == "GeoLite2-ASN.mmdb")
			}
			if err != nil {
				if name != "geosite.dat" && name != "geoip.dat" {
					layout, layoutError := geoMMDBMetadata(data)
					t.Logf("metadata layout=%+v error=%v", layout, layoutError)
					if layoutError == nil {
						offsets, treeError := geoMMDBOffsets(data, layout)
						t.Logf("tree offsets=%d error=%v", len(offsets), treeError)
					}
				}
				t.Fatal("public database did not pass bounded validation", err)
			}
			t.Logf("verified bytes=%d groups-or-records=%d", len(data), count)
		})
	}
}
