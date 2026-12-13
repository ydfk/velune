package corebridge

import (
	"bytes"
	"context"
	"encoding/binary"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"net/netip"
	"strings"
	"testing"
	"time"

	"github.com/klauspost/compress/zstd"
	"github.com/metacubex/mihomo/component/resolver"
	C "github.com/metacubex/mihomo/constant"
	P "github.com/metacubex/mihomo/constant/provider"
	"github.com/metacubex/mihomo/rules/provider"
)

func syntheticMRS(t testing.TB, behavior, text string) []byte {
	t.Helper()
	value := P.Domain
	if behavior == "ipcidr" {
		value = P.IPCIDR
	}
	var output bytes.Buffer
	if err := provider.ConvertToMrs([]byte(text), value, P.TextRule, &output); err != nil {
		t.Fatal(err)
	}
	return output.Bytes()
}
func mrsSource(behavior string) []byte {
	return []byte(fmt.Sprintf("mode: rule\nrule-providers:\n  routes:\n    type: file\n    path: routes.mrs\n    behavior: %s\n    format: mrs\nrules: ['RULE-SET,routes,DIRECT', 'MATCH,REJECT']\n", behavior))
}
func TestMRSPreparationFreezesCanonicalRulesAndInventory(t *testing.T) {
	for _, item := range []struct{ behavior, text string }{
		{"domain", "exact.test\n.suffix.test\n+.both.test\n*.wild.test\n例子.test\nexact.test\n"},
		{"ipcidr", "127.0.0.1/32\n192.0.2.0/25\n192.0.2.128/25\n2001:db8::/32\n"},
	} {
		t.Run(item.behavior, func(t *testing.T) {
			source := mrsSource(item.behavior)
			original := bytes.Clone(source)
			blob := syntheticMRS(t, item.behavior, item.text)
			directory := stagedResources(t, source, map[string][]byte{"rule": blob})
			compiled, err := CompileResourceConfiguration(source, directory)
			if err != nil {
				t.Fatal(err)
			}
			if !bytes.Equal(source, original) || bytes.Contains(compiled, []byte("routes.mrs")) {
				t.Fatal("source changed or external path retained")
			}
			plan, err := PlanResources(compiled)
			if err != nil || len(plan.Resources) != 0 {
				t.Fatal("frozen rules still external", err)
			}
			raw, err := readRawConfiguration(compiled)
			if err != nil {
				t.Fatal(err)
			}
			if raw.RuleProvider["routes"]["format"] != "yaml" {
				t.Fatal("frozen format was not normalized")
			}
			var expected bytes.Buffer
			behavior := P.Domain
			if item.behavior == "ipcidr" {
				behavior = P.IPCIDR
			}
			if err := provider.ConvertToMrs(blob, behavior, P.MrsRule, &expected); err != nil {
				t.Fatal(err)
			}
			values := raw.RuleProvider["routes"]["payload"].([]any)
			actual := []string{}
			for _, v := range values {
				actual = append(actual, v.(string))
			}
			if strings.Join(actual, "\n")+"\n" != expected.String() {
				t.Fatal("canonical public upstream rules differ")
			}
			metadata, err := DescribeResources(source, compiled)
			if err != nil {
				t.Fatal(err)
			}
			var inventory ResourceInventory
			if json.Unmarshal(metadata, &inventory) != nil || len(inventory.Providers) != 1 {
				t.Fatal("invalid inventory")
			}
			entry := inventory.Providers[0]
			if entry.Format != "mrs" || entry.SourceType != "file" || entry.PreparedPayloadCount == nil || *entry.PreparedPayloadCount != len(values) {
				t.Fatal("source format or prepared count lost")
			}
			read, err := ReadResourceRules(compiled, ResourceRuleQuery{Action: "list", ProviderID: entry.ID, Limit: 32})
			if err != nil {
				t.Fatal(err)
			}
			var reply ResourceRuleReply
			if json.Unmarshal(read, &reply) != nil || reply.Page == nil || reply.Page.MemberTotal != len(values) {
				t.Fatal("frozen rules not browsable")
			}
		})
	}
}
func TestMRSFrozenRulesCarryActualIPv4IPv6TCPUDP(t *testing.T) {
	for _, behavior := range []string{"domain", "ipcidr"} {
		for _, family := range []struct{ network, address, target, rule string }{
			{"4", "127.0.0.1", "192.0.2.20", "127.0.0.1/32"},
			{"6", "::1", "2001:db8::20", "::1/128"},
		} {
			t.Run(behavior+"/IPv"+family.network, func(t *testing.T) {
				tcp, err := net.Listen("tcp"+family.network, net.JoinHostPort(family.address, "0"))
				if err != nil {
					t.Fatal(err)
				}
				t.Cleanup(func() { tcp.Close() })
				go func() {
					for {
						conn, err := tcp.Accept()
						if err != nil {
							return
						}
						go func() { defer conn.Close(); _, _ = io.Copy(conn, conn) }()
					}
				}()
				udp, err := net.ListenPacket("udp"+family.network, net.JoinHostPort(family.address, "0"))
				if err != nil {
					t.Fatal(err)
				}
				t.Cleanup(func() { udp.Close() })
				go func() {
					buffer := make([]byte, 8192)
					for {
						n, peer, err := udp.ReadFrom(buffer)
						if err != nil {
							return
						}
						_, _ = udp.WriteTo(buffer[:n], peer)
					}
				}()
				rule := family.rule
				if behavior == "domain" {
					rule = "+.echo.velune.test"
				}
				source := append(mrsSource(behavior), []byte(fmt.Sprintf("ipv6: true\nhosts: {echo.velune.test: '%s'}\ndns: {enable: true, enhanced-mode: redir-host, nameserver: [127.0.0.1]}\n", family.address))...)
				directory := stagedResources(t, source, map[string][]byte{"rule": syntheticMRS(t, behavior, rule+"\n")})
				compiled, err := CompileResourceConfiguration(source, directory)
				if err != nil {
					t.Fatal(err)
				}
				runtime, err := StartRuntime(compiled, t.TempDir(), "")
				if err != nil {
					t.Fatal(err)
				}
				t.Cleanup(func() { runtime.Stop() })
				client := connectedClient(t, runtime)
				synthetic := netip.MustParseAddr(family.target)
				resolver.InsertHostByIP(synthetic, "echo.velune.test")
				for _, transport := range []string{"tcp", "udp"} {
					t.Run(transport, func(t *testing.T) {
						ctx, cancel := context.WithTimeout(t.Context(), 3*time.Second)
						defer cancel()
						address := tcp.Addr().String()
						if transport == "udp" {
							address = udp.LocalAddr().String()
						}
						target := netip.AddrPortFrom(synthetic, netip.MustParseAddrPort(address).Port())
						var conn net.Conn
						if transport == "tcp" {
							conn, err = client.DialTCP(ctx, "tcp"+family.network, netip.AddrPort{}, target)
						} else {
							conn, err = client.DialUDP(ctx, "udp"+family.network, netip.AddrPort{}, target)
						}
						if err != nil {
							t.Fatal(err)
						}
						defer conn.Close()
						_ = conn.SetDeadline(time.Now().Add(3 * time.Second))
						payload := []byte("actual-mrs-rule-" + transport + family.network)
						if _, err = conn.Write(payload); err != nil {
							t.Fatal(err)
						}
						output := make([]byte, len(payload))
						if _, err = io.ReadFull(conn, output); err != nil || !bytes.Equal(output, payload) {
							t.Fatal("MRS rule did not carry traffic", err)
						}
					})
				}
				matched := runtime.configuration.RuleProviders["routes"]
				if matched.Match(&C.Metadata{Host: "outside.invalid", DstIP: netip.MustParseAddr("203.0.113.8")}, C.RuleMatchHelper{}) {
					t.Fatal("nonmember matched frozen rules")
				}
			})
		}
	}
}
func TestMRSRejectsMalformedCompressedHeadersAndStructures(t *testing.T) {
	valid := syntheticMRS(t, "domain", "a.test\nb.test\n")
	decoder, err := zstd.NewReader(nil)
	if err != nil {
		t.Fatal(err)
	}
	defer decoder.Close()
	raw, err := decoder.DecodeAll(valid, nil)
	if err != nil {
		t.Fatal(err)
	}
	encoder, err := zstd.NewWriter(nil, zstd.WithEncoderConcurrency(1), zstd.WithWindowSize(1<<20))
	if err != nil {
		t.Fatal(err)
	}
	defer encoder.Close()
	mutations := map[string]func([]byte) []byte{
		"magic":          func(b []byte) []byte { b[0] = 'X'; return b },
		"behavior":       func(b []byte) []byte { b[4] = 1; return b },
		"negative-count": func(b []byte) []byte { binary.BigEndian.PutUint64(b[5:], ^uint64(0)); return b },
		"zero-count":     func(b []byte) []byte { binary.BigEndian.PutUint64(b[5:], 0); return b },
		"large-count":    func(b []byte) []byte { binary.BigEndian.PutUint64(b[5:], maxMRSRules+1); return b },
		"negative-extra": func(b []byte) []byte { binary.BigEndian.PutUint64(b[13:], ^uint64(0)); return b },
		"body-version":   func(b []byte) []byte { b[21] = 2; return b },
		"huge-leaves":    func(b []byte) []byte { binary.BigEndian.PutUint64(b[22:], ^uint64(0)); return b },
		"root-terminal":  func(b []byte) []byte { b[37] |= 1; return b },
		"no-leaves": func(b []byte) []byte {
			for i := 30; i < 38; i++ {
				b[i] = 0
			}
			return b
		},
		"trailing-body": func(b []byte) []byte { return append(b, 0) },
	}
	for name, mutate := range mutations {
		t.Run(name, func(t *testing.T) {
			if _, err := mrsResourcePayload(encoder.EncodeAll(mutate(bytes.Clone(raw)), nil), "domain"); err == nil {
				t.Fatal("malformed MRS accepted")
			}
		})
	}
	for n := 0; n < len(raw); n++ {
		if _, err := mrsResourcePayload(encoder.EncodeAll(raw[:n], nil), "domain"); err == nil {
			t.Fatalf("truncated decoded MRS accepted at %d", n)
		}
	}
	for n := 0; n < len(valid); n++ {
		if _, err := mrsResourcePayload(valid[:n], "domain"); err == nil {
			t.Fatalf("truncated compressed MRS accepted at %d", n)
		}
	}
	bomb := encoder.EncodeAll(make([]byte, maxMRSDecodedSize+1), nil)
	if _, err := mrsResourcePayload(bomb, "domain"); err == nil {
		t.Fatal("decoded size limit missing")
	}
	for _, text := range []string{
		"rule-providers: {r: {type: file, path: r.mrs, format: mrs, behavior: classical}}",
		"rule-providers: {r: {type: inline, format: mrs, behavior: domain, payload: [a.test]}}",
	} {
		if _, err := PlanResources([]byte(text)); err != ErrResourceUnsupported {
			t.Fatal("unsupported MRS declaration accepted", err)
		}
	}
}
