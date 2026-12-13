package corebridge

import (
	"net/netip"
	"testing"
)

func TestModernProtocolsOverPacketFlow(t *testing.T) {
	for _, variant := range []string{
		"2022-blake3-aes-128-gcm", "2022-blake3-aes-256-gcm", "2022-blake3-chacha20-poly1305",
		"hysteria2", "hysteria2-salamander", "tuic-v5-native", "tuic-v5-quic",
	} {
		t.Run(variant, func(t *testing.T) {
			fixture := newModernProtocolFixture(t, variant)
			runtime := fixture.startRuntime(t, "")
			fixture.startServer(t)
			client := connectedClient(t, runtime)
			for _, target := range []string{"192.0.2.20:443", "[2001:db8::20]:443"} {
				destination := netip.MustParseAddrPort(target)
				family := "ipv4"
				if destination.Addr().Is6() {
					family = "ipv6"
				}
				for _, transport := range []string{"tcp", "udp"} {
					t.Run(transport+"-"+family, func(t *testing.T) { modernProtocolEcho(t, client, transport, true, destination) })
				}
			}
			if fixture.backend.forwarded.Load() < 3 {
				t.Fatal("local protocol service did not forward both transports")
			}
		})
	}
}

func TestModernProtocolAuthenticationAndCertificateRejection(t *testing.T) {
	for _, test := range []struct{ variant, mutation string }{
		{"2022-blake3-aes-128-gcm", "wrong-password"},
		{"hysteria2", "wrong-password"}, {"tuic-v5-native", "wrong-password"},
		{"hysteria2", "wrong-server-name"}, {"tuic-v5-native", "wrong-server-name"},
		{"hysteria2", "untrusted-certificate"}, {"tuic-v5-native", "untrusted-certificate"},
	} {
		t.Run(test.variant+"/"+test.mutation, func(t *testing.T) {
			fixture := newModernProtocolFixture(t, test.variant)
			runtime := fixture.startRuntime(t, test.mutation)
			fixture.startServer(t)
			verifyModernPeerRejection(t, fixture, runtime, test.mutation)
			client := connectedClient(t, runtime)
			for _, transport := range []string{"tcp", "udp"} {
				t.Run(transport, func(t *testing.T) {
					modernProtocolEcho(t, client, transport, false, netip.MustParseAddrPort("192.0.2.20:443"))
				})
			}
			runtime.Stop()
			if fixture.backend.forwarded.Load() != 0 {
				t.Fatal("rejected peer reached local forwarding backend")
			}
		})
	}
}
