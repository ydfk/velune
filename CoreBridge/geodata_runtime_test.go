package corebridge

import (
	"bytes"
	"fmt"
	"io"
	"net"
	"net/netip"
	"os"
	"path/filepath"
	goruntime "runtime"
	"testing"

	"github.com/metacubex/mihomo/component/geodata/router"
	"github.com/metacubex/mihomo/component/resolver"
	C "github.com/metacubex/mihomo/constant"
	"google.golang.org/protobuf/proto"
)

func stageGeoFixture(t testing.TB, directory, name string, data []byte) {
	t.Helper()
	if err := os.MkdirAll(filepath.Join(directory, "resources"), 0700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(directory, "resources", resourceFilename("geodata", name)), data, 0600); err != nil {
		t.Fatal(err)
	}
}
func geoFixture(t testing.TB, name string) []byte {
	t.Helper()
	switch name {
	case "geosite":
		return syntheticGeoDAT(t, true)
	case "geoip":
		var list router.GeoIPList
		if err := proto.Unmarshal(syntheticGeoDAT(t, false), &list); err != nil {
			t.Fatal(err)
		}
		address := netip.MustParseAddr("2001:db8::").As16()
		list.Entry[0].Cidr = append(list.Entry[0].Cidr, &router.CIDR{Ip: address[:], Prefix: 32})
		data, err := proto.Marshal(&list)
		if err != nil {
			t.Fatal(err)
		}
		return data
	case "mmdb":
		return syntheticGeoMMDB("Meta-geoip0", "cn")
	case "asn":
		return syntheticGeoMMDB("GeoLite2-ASN", map[string]any{"autonomous_system_number": uint64(64512), "autonomous_system_organization": "synthetic"})
	}
	t.Fatal("unknown synthetic Geo fixture")
	return nil
}
func geoSource(name, rule string) []byte {
	mode := name == "geoip"
	return []byte(fmt.Sprintf("mode: rule\ngeodata-mode: %t\nipv6: true\nrules:\n - %s,DIRECT\n - MATCH,REJECT\n", mode, rule))
}
func compileGeoFixture(t testing.TB, source []byte) ([]byte, string) {
	t.Helper()
	plan, err := PlanResources(source)
	if err != nil {
		t.Fatal(err)
	}
	directory := t.TempDir()
	for _, request := range plan.Resources {
		if request.Kind == "geodata" {
			stageGeoFixture(t, directory, request.Name, geoFixture(t, request.Name))
		}
	}
	compiled, err := CompileResourceConfiguration(source, directory)
	if err != nil {
		t.Fatal(err)
	}
	return compiled, directory
}

func TestGeoFrozenRulesCarryIPv4AndIPv6TCPAndUDP(t *testing.T) {
	for _, item := range []struct{ name, rule string }{{"geosite", "GEOSITE,cn"}, {"geoip", "GEOIP,CN"}, {"mmdb", "GEOIP,CN"}, {"asn", "IP-ASN,64512"}} {
		t.Run(item.name, func(t *testing.T) {
			for _, family := range []struct{ number, address, target string }{{"4", "127.0.0.1", "192.0.2.20"}, {"6", "::1", "2001:db8::20"}} {
				t.Run("IPv"+family.number, func(t *testing.T) {
					tcp, err := net.Listen("tcp"+family.number, net.JoinHostPort(family.address, "0"))
					if err != nil {
						t.Fatal(err)
					}
					defer tcp.Close()
					go func() {
						for {
							conn, err := tcp.Accept()
							if err != nil {
								return
							}
							go func() { defer conn.Close(); io.Copy(conn, conn) }()
						}
					}()
					udp, err := net.ListenPacket("udp"+family.number, net.JoinHostPort(family.address, "0"))
					if err != nil {
						t.Fatal(err)
					}
					defer udp.Close()
					go func() {
						buffer := make([]byte, 8192)
						for {
							n, peer, err := udp.ReadFrom(buffer)
							if err != nil {
								return
							}
							udp.WriteTo(buffer[:n], peer)
						}
					}()
					source := append(geoSource(item.name, item.rule), []byte(fmt.Sprintf("hosts: {echo.velune.test: '%s'}\ndns: {enable: true, enhanced-mode: redir-host, nameserver: [127.0.0.1]}\n", family.address))...)
					original := bytes.Clone(source)
					compiled, directory := compileGeoFixture(t, source)
					if !bytes.Equal(source, original) {
						t.Fatal("source changed")
					}
					runtime, err := StartRuntime(compiled, directory, "")
					if err != nil {
						t.Fatal(err)
					}
					defer runtime.Stop()
					home := runtime.geo.home
					client := connectedClient(t, runtime)
					resolver.InsertHostByIP(netip.MustParseAddr(family.target), "echo.velune.test")
					for _, transport := range []string{"tcp", "udp"} {
						t.Run(transport, func(t *testing.T) {
							address := tcp.Addr().String()
							if transport == "udp" {
								address = udp.LocalAddr().String()
							}
							destination := netip.AddrPortFrom(netip.MustParseAddr(family.target), netip.MustParseAddrPort(address).Port())
							modernProtocolEcho(t, client, transport, true, destination)
						})
					}
					runtime.Stop()
					if _, err := os.Stat(home); !os.IsNotExist(err) {
						t.Fatal("Geo runtime directory survived stop", err)
					}
				})
			}
		})
	}
}

func TestGeoReadersAndMatchersUseNewDatasetAfterRestart(t *testing.T) {
	for _, item := range []struct{ name, rule string }{{"geosite", "GEOSITE,cn"}, {"geoip", "GEOIP,CN"}, {"mmdb", "GEOIP,CN"}, {"asn", "IP-ASN,64512"}} {
		t.Run(item.name, func(t *testing.T) {
			compiled, directory := compileGeoFixture(t, geoSource(item.name, item.rule))
			for generation := 0; generation < 2; generation++ {
				runtime, err := StartRuntime(compiled, directory, "")
				if err != nil {
					t.Fatal(err)
				}
				metadata := &C.Metadata{Host: "echo.velune.test", DstIP: netip.MustParseAddr("192.0.2.20")}
				matched, _ := runtime.configuration.Rules[0].Match(metadata, C.RuleMatchHelper{})
				runtime.Stop()
				if matched != (generation == 0) {
					t.Fatal("Geo cache crossed dataset generations", item.name, generation, matched)
				}
				switch item.name {
				case "geosite":
					var list router.GeoSiteList
					proto.Unmarshal(geoFixture(t, "geosite"), &list)
					list.Entry[0].Domain = []*router.Domain{{Type: router.Domain_Full, Value: "other.test"}}
					data, _ := proto.Marshal(&list)
					stageGeoFixture(t, directory, item.name, data)
				case "geoip":
					var list router.GeoIPList
					proto.Unmarshal(geoFixture(t, "geoip"), &list)
					list.Entry[0].Cidr = []*router.CIDR{{Ip: []byte{203, 0, 113, 0}, Prefix: 24}}
					data, _ := proto.Marshal(&list)
					stageGeoFixture(t, directory, item.name, data)
				case "mmdb":
					stageGeoFixture(t, directory, item.name, syntheticGeoMMDB("Meta-geoip0", "us"))
				case "asn":
					stageGeoFixture(t, directory, item.name, syntheticGeoMMDB("GeoLite2-ASN", map[string]any{"autonomous_system_number": uint64(64513)}))
				}
				compiled, err = CompileResourceConfiguration(geoSource(item.name, item.rule), directory)
				if err != nil {
					t.Fatal(err)
				}
			}
		})
	}
}

func TestGeoScopeUsesLowHeapForLargeResources(t *testing.T) {
	// 构造接近真实订阅规模的合成 Geo 资源（GeoSite ~10 MiB，Country.mmdb ~6 MiB），验证采用流式校验与 mmap 打开后堆内存保持低位。
	const siteGroupCount = 40
	const domainsPerGroup = 10000
	entries := make([]*router.GeoSite, 0, siteGroupCount+1)
	entries = append(entries, &router.GeoSite{
		CountryCode: "CN",
		Domain:      []*router.Domain{{Type: router.Domain_Domain, Value: "velune.test"}},
	})
	for g := 0; g < siteGroupCount; g++ {
		domains := make([]*router.Domain, 0, domainsPerGroup)
		for d := 0; d < domainsPerGroup; d++ {
			domains = append(domains, &router.Domain{Type: router.Domain_Domain, Value: fmt.Sprintf("item-%02d-%05d.example.test", g, d)})
		}
		entries = append(entries, &router.GeoSite{CountryCode: fmt.Sprintf("GRP%02d", g), Domain: domains})
	}
	geoSiteData, err := proto.Marshal(&router.GeoSiteList{Entry: entries})
	if err != nil {
		t.Fatal(err)
	}
	// 构造含大量未引用填充区域的合法 MMDB（数据区尾部补零位于 marker 之前，保证约 6 MiB 体积）。
	mmdbBase := syntheticGeoMMDB("Meta-geoip0", "cn")
	markerIdx := bytes.Index(mmdbBase, geoMMDBMarker)
	if markerIdx < 0 {
		t.Fatal("missing marker in synthetic MMDB")
	}
	padding := make([]byte, 6*1024*1024)
	mmdbData := make([]byte, 0, len(mmdbBase)+len(padding))
	mmdbData = append(mmdbData, mmdbBase[:markerIdx]...)
	mmdbData = append(mmdbData, padding...)
	mmdbData = append(mmdbData, mmdbBase[markerIdx:]...)

	totalAssetBytes := len(geoSiteData) + len(mmdbData)
	t.Logf("合成 Geo 资源总大小: GeoSite=%d bytes, MMDB=%d bytes, 合计=%d bytes", len(geoSiteData), len(mmdbData), totalAssetBytes)

	source := []byte("mode: rule\ngeodata-mode: false\nrules:\n  - GEOSITE,cn,DIRECT\n  - GEOIP,CN,DIRECT\n  - MATCH,REJECT\n")
	directory := t.TempDir()
	stageGeoFixture(t, directory, "geosite", geoSiteData)
	stageGeoFixture(t, directory, "mmdb", mmdbData)
	compiled, err := CompileResourceConfiguration(source, directory)
	if err != nil {
		t.Fatal(err)
	}
	goruntime.GC()
	var before goruntime.MemStats
	goruntime.ReadMemStats(&before)

	runtime, err := StartRuntime(compiled, directory, "")
	if err != nil {
		t.Fatal(err)
	}
	home := runtime.geo.home
	goruntime.GC()
	var after goruntime.MemStats
	goruntime.ReadMemStats(&after)

	siteMatch, _ := runtime.configuration.Rules[0].Match(&C.Metadata{Host: "velune.test"}, C.RuleMatchHelper{})
	ipMatch, _ := runtime.configuration.Rules[1].Match(&C.Metadata{DstIP: netip.MustParseAddr("192.0.2.1")}, C.RuleMatchHelper{})
	if err := runtime.Stop(); err != nil {
		t.Fatal(err)
	}
	if _, err := os.Stat(home); !os.IsNotExist(err) {
		t.Fatal("Geo runtime directory survived stop", err)
	}
	if !siteMatch || !ipMatch {
		t.Fatalf("expected GeoSite and MMDB match: site=%v ip=%v", siteMatch, ipMatch)
	}
	var retained int64
	if after.HeapAlloc > before.HeapAlloc {
		retained = int64(after.HeapAlloc - before.HeapAlloc)
	}
	t.Logf("启动后 Go HeapAlloc 增量: %d bytes (原文件合计 %d bytes)", retained, totalAssetBytes)
	// MMDB 应通过 mmap 零堆常驻，GeoSite 通过 succinct matcher 压缩；要求常驻增量显著低于原始资源总大小。
	if retained >= int64(totalAssetBytes) {
		t.Fatalf("heap retained too high: retained=%d totalAssetBytes=%d", retained, totalAssetBytes)
	}
}
