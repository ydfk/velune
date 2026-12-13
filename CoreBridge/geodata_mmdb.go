package corebridge

import (
	"strconv"
	"strings"

	"github.com/oschwald/maxminddb-golang"
)

func validateGeoMMDB(data []byte, asn bool) (int, error) {
	if len(data) == 0 || len(data) > MaxResourceSize {
		return 0, ErrResource
	}
	layout, err := geoMMDBMetadata(data)
	if err != nil {
		return 0, err
	}
	offsets, err := geoMMDBOffsets(data, layout)
	if err != nil {
		return 0, err
	}
	reader, err := maxminddb.FromBytes(data)
	if err != nil {
		return 0, ErrResource
	}
	defer reader.Close()
	total := 0
	for offset := range offsets {
		decoder := geoRecordReader{totalVisits: &total}
		if err := reader.Decode(offset, &decoder); err != nil {
			return 0, ErrResource
		}
		if !decoder.rootSet || len(decoder.stack) != 0 {
			return 0, ErrResource
		}
		if err := validateGeoMMDBRecord(decoder.root, reader.Metadata.DatabaseType, asn); err != nil {
			return 0, err
		}
	}
	return len(offsets), nil
}
func validateGeoMMDBRecord(record any, database string, asn bool) error {
	if !asn {
		switch database {
		case "sing-geoip":
			if _, ok := record.(string); !ok {
				return ErrResource
			}
			return nil
		case "Meta-geoip0":
			if _, ok := record.(string); ok {
				return nil
			}
			values, ok := record.([]any)
			if !ok {
				return ErrResource
			}
			for _, value := range values {
				if _, ok := value.(string); !ok {
					return ErrResource
				}
			}
			return nil
		default:
			root, ok := record.(map[string]any)
			if !ok {
				return ErrResource
			}
			if country, exists := root["country"]; exists {
				mapping, ok := country.(map[string]any)
				if !ok {
					return ErrResource
				}
				if code, exists := mapping["iso_code"]; exists {
					if _, ok := code.(string); !ok {
						return ErrResource
					}
				}
			}
			return nil
		}
	}
	root, ok := record.(map[string]any)
	if !ok {
		return ErrResource
	}
	switch database {
	case "GeoLite2-ASN", "DBIP-ASN-Lite (compat=GeoLite2-ASN)":
		if number, exists := root["autonomous_system_number"]; exists {
			value, ok := number.(uint64)
			if !ok || value > 1<<32-1 {
				return ErrResource
			}
		}
		if value, exists := root["autonomous_system_organization"]; exists {
			if _, ok := value.(string); !ok {
				return ErrResource
			}
		}
	case "ipinfo generic_asn_free.mmdb":
		value, ok := root["asn"].(string)
		if !ok || !strings.HasPrefix(value, "AS") || len(value) <= 2 {
			return ErrResource
		}
		if _, err := strconv.ParseUint(value[2:], 10, 32); err != nil {
			return ErrResource
		}
		if value, exists := root["name"]; exists {
			if _, ok := value.(string); !ok {
				return ErrResource
			}
		}
	default:
		return ErrResourceUnsupported
	}
	return nil
}
