package corebridge

import (
	"bytes"
	"encoding/binary"
	"sort"
	"testing"

	"github.com/metacubex/mihomo/component/geodata/router"
	"google.golang.org/protobuf/proto"
)

func syntheticGeoDAT(t testing.TB, site bool) []byte {
	t.Helper()
	var message proto.Message
	if site {
		message = &router.GeoSiteList{Entry: []*router.GeoSite{{CountryCode: "CN", Domain: []*router.Domain{
			{Type: router.Domain_Domain, Value: "velune.test"},
			{Type: router.Domain_Full, Value: "exact.example.test"},
			{Type: router.Domain_Plain, Value: "keyword"},
			{Type: router.Domain_Regex, Value: "^regex[0-9]+\\.test$", Attribute: []*router.Domain_Attribute{{Key: "ads", TypedValue: &router.Domain_Attribute_BoolValue{BoolValue: true}}}},
		}}}}
	} else {
		message = &router.GeoIPList{Entry: []*router.GeoIP{{CountryCode: "CN", Cidr: []*router.CIDR{
			{Ip: []byte{127, 0, 0, 0}, Prefix: 8}, {Ip: []byte{192, 0, 2, 0}, Prefix: 24},
			{Ip: []byte{0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1}, Prefix: 128},
		}}}}
	}
	data, err := proto.Marshal(message)
	if err != nil {
		t.Fatal(err)
	}
	return data
}

// 小型 MMDB 编码器只构造测试使用的无指针记录；不进入产品。
func geoTestMMDBValue(value any) []byte {
	switch v := value.(type) {
	case string:
		if len(v) < 29 {
			return append([]byte{0x40 | byte(len(v))}, []byte(v)...)
		}
		if len(v) < 285 {
			return append([]byte{0x5d, byte(len(v) - 29)}, []byte(v)...)
		}
		panic("synthetic MMDB string exceeds fixture encoder budget")
	case uint64:
		var buffer [8]byte
		binary.BigEndian.PutUint64(buffer[:], v)
		first := 0
		for first < 8 && buffer[first] == 0 {
			first++
		}
		return append([]byte{byte(8 - first), 2}, buffer[first:]...)
	case []any:
		output := []byte{byte(len(v)), 4}
		for _, value := range v {
			output = append(output, geoTestMMDBValue(value)...)
		}
		return output
	case map[string]any:
		keys := make([]string, 0, len(v))
		for key := range v {
			keys = append(keys, key)
		}
		sort.Strings(keys)
		output := []byte{0xe0 | byte(len(v))}
		for _, key := range keys {
			output = append(output, geoTestMMDBValue(key)...)
			output = append(output, geoTestMMDBValue(v[key])...)
		}
		return output
	default:
		panic("unsupported synthetic MMDB value")
	}
}
func syntheticGeoMMDB(database string, value any) []byte {
	return syntheticGeoMMDBDepth(database, value, 1, 6)
}
func syntheticGeoMMDBDepth(database string, value any, depth, version int) []byte {
	// 全零前缀通向合成记录；其他分支为空，覆盖完整 32/128 位地址深度。
	output := []byte{}
	for index := 0; index < depth; index++ {
		left := index + 1
		if index == depth-1 {
			left = depth + 16
		}
		output = append(output, byte(left>>16), byte(left>>8), byte(left), byte(depth>>16), byte(depth>>8), byte(depth))
	}
	output = append(output, make([]byte, 16)...)
	output = append(output, geoTestMMDBValue(value)...)
	output = append(output, geoMMDBMarker...)
	metadata := map[string]any{"binary_format_major_version": uint64(2), "binary_format_minor_version": uint64(0),
		"node_count": uint64(depth), "record_size": uint64(24), "ip_version": uint64(version), "build_epoch": uint64(1),
		"database_type": database, "languages": []any{"en"}, "description": map[string]any{"en": "synthetic"}}
	return append(output, geoTestMMDBValue(metadata)...)
}
func TestGeoBinaryValidationAcceptsPinnedDatabaseShapes(t *testing.T) {
	for _, site := range []bool{false, true} {
		if count, err := validateGeoProto(syntheticGeoDAT(t, site), site); err != nil || count != 1 {
			t.Fatal("synthetic DAT rejected", site, count, err)
		}
	}
	for _, item := range []struct {
		name   string
		record any
		asn    bool
	}{
		{"GeoLite2-Country", map[string]any{"country": map[string]any{"iso_code": "CN"}}, false},
		{"sing-geoip", "cn", false}, {"Meta-geoip0", []any{"cn", "test"}, false},
		{"GeoLite2-ASN", map[string]any{"autonomous_system_number": uint64(64512), "autonomous_system_organization": "synthetic"}, true},
		{"ipinfo generic_asn_free.mmdb", map[string]any{"asn": "AS64512", "name": "synthetic"}, true},
	} {
		t.Run(item.name, func(t *testing.T) {
			if count, err := validateGeoMMDB(syntheticGeoMMDB(item.name, item.record), item.asn); err != nil || count != 1 {
				t.Fatal("synthetic MMDB rejected", count, err)
			}
		})
	}
}
func TestGeoMMDBRejectsDangerousRecordShapesAndTrees(t *testing.T) {
	for _, item := range []struct {
		name   string
		record any
		asn    bool
	}{
		{"Meta-geoip0", []any{uint64(1)}, false}, {"sing-geoip", map[string]any{}, false},
		{"GeoLite2-Country", map[string]any{"country": "CN"}, false},
		{"ipinfo generic_asn_free.mmdb", map[string]any{}, true},
		{"ipinfo generic_asn_free.mmdb", map[string]any{"asn": "A"}, true},
		{"GeoLite2-ASN", map[string]any{"autonomous_system_number": "AS64512"}, true},
		{"unknown-asn", map[string]any{}, true},
	} {
		if _, err := validateGeoMMDB(syntheticGeoMMDB(item.name, item.record), item.asn); err == nil {
			t.Fatal("dangerous record accepted", item.name)
		}
	}
	valid := syntheticGeoMMDB("Meta-geoip0", "cn")
	for n := 0; n < len(valid); n++ {
		if _, err := validateGeoMMDB(valid[:n], false); err == nil {
			t.Fatalf("truncated MMDB accepted at %d", n)
		}
	}
	cycle := bytes.Clone(valid)
	copy(cycle[:3], []byte{0, 0, 0})
	if _, err := validateGeoMMDB(cycle, false); err == nil {
		t.Fatal("tree cycle accepted")
	}
	badPointer := bytes.Clone(valid)
	copy(badPointer[:3], []byte{255, 255, 255})
	if _, err := validateGeoMMDB(badPointer, false); err == nil {
		t.Fatal("outside data pointer accepted")
	}
	huge := append([]byte{0, 0, 1, 0, 0, 1}, make([]byte, 16)...)
	huge = append(huge, geoMMDBMarker...)
	huge = append(huge, 0xff, 0xff, 0xff, 0xff)
	if _, err := validateGeoMMDB(huge, false); err == nil {
		t.Fatal("declared huge metadata map accepted")
	}
}
func TestGeoDATRejectsInvalidCIDRRegexWireAndMissingCN(t *testing.T) {
	for _, site := range []bool{false, true} {
		valid := syntheticGeoDAT(t, site)
		for n := 0; n < len(valid); n++ {
			// 最后一个完整 protobuf 分组的边界也合法，因此只要求非法截断不会崩溃。
			_, _ = validateGeoProto(valid[:n], site)
		}
		for _, input := range [][]byte{{}, {0x0b, 0x0c}, {0x0a, 0xff, 0xff, 0xff, 0xff, 0x7f}} {
			if _, err := validateGeoProto(input, site); err == nil {
				t.Fatal("malformed DAT accepted")
			}
		}
	}
	bad := &router.GeoIPList{Entry: []*router.GeoIP{{CountryCode: "CN", Cidr: []*router.CIDR{{Ip: []byte{1, 2, 3}, Prefix: 24}}}}}
	data, _ := proto.Marshal(bad)
	if _, err := validateGeoProto(data, false); err == nil {
		t.Fatal("invalid IP length accepted")
	}
	bad.Entry[0].Cidr[0].Ip = []byte{1, 2, 3, 4}
	bad.Entry[0].Cidr[0].Prefix = 33
	data, _ = proto.Marshal(bad)
	if _, err := validateGeoProto(data, false); err == nil {
		t.Fatal("invalid IP prefix accepted")
	}
	site := &router.GeoSiteList{Entry: []*router.GeoSite{{CountryCode: "CN", Domain: []*router.Domain{{Type: router.Domain_Regex, Value: "["}}}}}
	data, _ = proto.Marshal(site)
	if _, err := validateGeoProto(data, true); err == nil {
		t.Fatal("invalid regex accepted")
	}
	site.Entry[0].CountryCode = "US"
	site.Entry[0].Domain[0].Value = "valid"
	data, _ = proto.Marshal(site)
	if _, err := validateGeoProto(data, true); err == nil {
		t.Fatal("missing upstream CN verification group accepted")
	}
}

func TestGeoMMDBUsesAddressWidthRatherThanVersionForTreeDepth(t *testing.T) {
	for _, item := range []struct{ version, bits int }{{4, 32}, {6, 128}} {
		data := syntheticGeoMMDBDepth("Meta-geoip0", "cn", item.bits, item.version)
		if _, err := validateGeoMMDB(data, false); err != nil {
			t.Fatal("valid full address width rejected", item.version, err)
		}
		data = syntheticGeoMMDBDepth("Meta-geoip0", "cn", item.bits+1, item.version)
		if _, err := validateGeoMMDB(data, false); err == nil {
			t.Fatal("tree deeper than address width accepted", item.version)
		}
	}
}
