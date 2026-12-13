package corebridge

import (
	"bytes"
	"fmt"
	"io"
	"net"
	"net/netip"
	"os"
	"path/filepath"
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
