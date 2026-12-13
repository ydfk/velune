package corebridge

import "testing"

func FuzzGeoBinaryBoundaries(f *testing.F) {
	f.Add(byte(0), syntheticGeoDAT(f, true))
	f.Add(byte(1), syntheticGeoDAT(f, false))
	f.Add(byte(2), syntheticGeoMMDB("Meta-geoip0", "cn"))
	f.Add(byte(3), syntheticGeoMMDB("GeoLite2-ASN", map[string]any{"autonomous_system_number": uint64(64512)}))
	f.Fuzz(func(t *testing.T, kind byte, data []byte) {
		if len(data) > 1<<20 {
			return
		}
		switch kind % 4 {
		case 0:
			_, _ = validateGeoProto(data, true)
		case 1:
			_, _ = validateGeoProto(data, false)
		case 2:
			_, _ = validateGeoMMDB(data, false)
		case 3:
			_, _ = validateGeoMMDB(data, true)
		}
	})
}
