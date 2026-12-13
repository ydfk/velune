package corebridge

import (
	"net/netip"
	"net/url"
	"testing"

	"go.yaml.in/yaml/v3"
)

func TestNodeURIModernConversionOverPacketFlow(t *testing.T) {
	for _, variant := range []string{"hysteria2", "hysteria2-salamander", "tuic-v5-native", "tuic-v5-quic"} {
		t.Run(variant, func(t *testing.T) {
			fixture := newModernProtocolFixture(t, variant)
			fixture.password = "synthetic:+/%@# 密码"
			var text string
			query := url.Values{"sni": []string{"velune.test"}, "alpn": []string{"h3"}}
			if fixture.isHysteria() {
				if variant == "hysteria2-salamander" {
					query.Set("obfs", "salamander")
					query.Set("obfs-password", "synthetic-obfuscation")
				}
				text = "hy2://" + url.User(fixture.password).String() + "@" + fixture.address.String() + "?" + query.Encode()
			} else {
				query.Set("congestion_control", "cubic")
				mode := "native"
				if variant == "tuic-v5-quic" {
					mode = "quic"
				}
				query.Set("udp_relay_mode", mode)
				text = "tuic://" + url.UserPassword(modernFixtureUUID, fixture.password).String() + "@" + fixture.address.String() + "?" + query.Encode()
			}
			result := convertURIForTest(t, text)
			var document map[string]any
			if yaml.Unmarshal([]byte(result.YAML), &document) != nil {
				t.Fatal("invalid YAML")
			}
			document["ipv6"] = true
			document["tls"] = map[string]any{"custom-certifactes": []string{fixture.certificate}}
			content, err := yaml.Marshal(document)
			if err != nil {
				t.Fatal(err)
			}
			runtime, err := StartRuntime(content, t.TempDir(), "")
			if err != nil {
				t.Fatal(err)
			}
			t.Cleanup(func() { runtime.Stop() })
			fixture.startServer(t)
			client := connectedClient(t, runtime)
			for _, target := range []string{"192.0.2.20:443", "[2001:db8::20]:443"} {
				for _, transport := range []string{"tcp", "udp"} {
					t.Run(transport+"/"+target, func(t *testing.T) { modernProtocolEcho(t, client, transport, true, netip.MustParseAddrPort(target)) })
				}
			}
			if fixture.backend.forwarded.Load() < 3 {
				t.Fatal("converted modern client did not reach both server transports")
			}
		})
	}
}
