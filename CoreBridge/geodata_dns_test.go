package corebridge

import (
	"fmt"
	"net"
	"testing"

	"github.com/metacubex/mihomo/component/geodata/router"
	D "github.com/miekg/dns"
	"google.golang.org/protobuf/proto"
)

func geoDNSFixture(t *testing.T, v4, v6 string) string {
	t.Helper()
	socket, err := net.ListenPacket("udp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	server := &D.Server{PacketConn: socket, Handler: D.HandlerFunc(func(w D.ResponseWriter, q *D.Msg) {
		response := new(D.Msg)
		response.SetReply(q)
		if len(q.Question) > 0 {
			header := D.RR_Header{Name: q.Question[0].Name, Rrtype: q.Question[0].Qtype, Class: D.ClassINET, Ttl: 1}
			if header.Rrtype == D.TypeA {
				response.Answer = []D.RR{&D.A{Hdr: header, A: net.ParseIP(v4)}}
			}
			if header.Rrtype == D.TypeAAAA {
				response.Answer = []D.RR{&D.AAAA{Hdr: header, AAAA: net.ParseIP(v6)}}
			}
		}
		w.WriteMsg(response)
	})}
	go server.ActivateAndServe()
	t.Cleanup(func() { server.Shutdown() })
	return "udp://" + socket.LocalAddr().String()
}
func TestGeoDNSPolicyAndFallbackUsePreparedDatabases(t *testing.T) {
	for _, name := range []string{"geosite", "geoip", "mmdb"} {
		t.Run(name, func(t *testing.T) {
			for _, match := range []bool{true, false} {
				t.Run(fmt.Sprintf("match-%t", match), func(t *testing.T) {
					primary := geoDNSFixture(t, "192.0.2.20", "2001:db8::20")
					alternate := geoDNSFixture(t, "203.0.113.9", "2002:db8::9")
					policy := fmt.Sprintf("fallback: ['%s']\n  fallback-filter: {geoip: true, geoip-code: CN}", alternate)
					if name == "geosite" {
						policy = fmt.Sprintf("nameserver-policy: {'geosite:cn': ['%s']}", primary)
						primary = alternate
					}
					source := []byte(fmt.Sprintf("mode: rule\nipv6: true\ngeodata-mode: %t\nrules: ['MATCH,DIRECT']\ndns:\n  enable: true\n  ipv6: true\n  enhanced-mode: redir-host\n  default-nameserver: [127.0.0.1]\n  nameserver: ['%s']\n  %s\n", name == "geoip", primary, policy))
					plan, err := PlanResources(source)
					if err != nil || len(plan.Resources) != 1 || plan.Resources[0].Name != name {
						t.Fatal("DNS Geo not planned", err, plan)
					}
					directory := t.TempDir()
					data := geoFixture(t, name)
					if !match && name == "mmdb" {
						data = syntheticGeoMMDB("Meta-geoip0", "us")
					}
					if !match && name == "geoip" {
						list := &router.GeoIPList{Entry: []*router.GeoIP{{CountryCode: "CN", Cidr: []*router.CIDR{{Ip: []byte{203, 0, 113, 0}, Prefix: 24}}}}}
						data, err = proto.Marshal(list)
						if err != nil {
							t.Fatal(err)
						}
					}
					stageGeoFixture(t, directory, name, data)
					compiled, err := CompileResourceConfiguration(source, directory)
					if err != nil {
						t.Fatal(err)
					}
					runtime, err := StartRuntime(compiled, directory, "")
					if err != nil {
						t.Fatal(err)
					}
					defer runtime.Stop()
					client := connectedClient(t, runtime)
					for _, transport := range []string{"udp", "tcp"} {
						for _, qtype := range []uint16{D.TypeA, D.TypeAAAA} {
							t.Run(fmt.Sprintf("%s-%d", transport, qtype), func(t *testing.T) {
								query := fmt.Sprintf("%s-%d.velune.test.", transport, qtype)
								if name == "geosite" && !match {
									query = fmt.Sprintf("%s-%d.outside.test.", transport, qtype)
								}
								response := encryptedDNSQuery(t, client, transport, query, qtype)
								if response.Rcode != D.RcodeSuccess || len(response.Answer) != 1 {
									t.Fatal("Geo DNS answer unavailable", response)
								}
								expected := "192.0.2.20"
								if qtype == D.TypeAAAA {
									expected = "2001:db8::20"
								}
								if !match {
									expected = "203.0.113.9"
									if qtype == D.TypeAAAA {
										expected = "2002:db8::9"
									}
								}
								actual := ""
								switch answer := response.Answer[0].(type) {
								case *D.A:
									actual = answer.A.String()
								case *D.AAAA:
									actual = answer.AAAA.String()
								}
								if actual != expected {
									t.Fatal("Geo DNS policy/fallback ignored", actual, expected)
								}
							})
						}
					}
				})
			}
		})
	}
}
