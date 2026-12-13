package corebridge

import (
	"crypto/x509"
	"encoding/pem"
	"net"
	"net/netip"
	"testing"
	"time"

	"github.com/metacubex/mihomo/component/ca"
)

// 黑洞只确认拨号已经发出，不提供成功回复；停止后立即装载不同的全局配置。
func TestPacketSessionDrainsPendingQUICBeforeRestart(t *testing.T) {
	for _, transport := range []string{"tcp", "udp"} {
		t.Run(transport, func(t *testing.T) {
			fixture := newModernProtocolFixture(t, "tuic-v5-native")
			runtime := fixture.startRuntime(t, "")
			client := connectedClient(t, runtime)
			destination := netip.MustParseAddrPort("192.0.2.20:443")
			var conn net.Conn
			var err error
			if transport == "tcp" {
				conn, err = client.DialTCP(t.Context(), "tcp4", netip.AddrPort{}, destination)
			} else {
				conn, err = client.DialUDP(t.Context(), "udp4", netip.AddrPort{}, destination)
			}
			if err != nil {
				t.Fatal(err)
			}
			defer conn.Close()
			if _, err := conn.Write([]byte("synthetic pending dial")); err != nil {
				t.Fatal(err)
			}
			if err := fixture.sockets.udp.SetReadDeadline(time.Now().Add(2 * time.Second)); err != nil {
				t.Fatal(err)
			}
			if _, _, err := fixture.sockets.udp.ReadFrom(make([]byte, 4096)); err != nil {
				t.Fatalf("dial did not reach controlled blackhole: %v", err)
			}
			began := time.Now()
			if err := runtime.Stop(); err != nil {
				t.Fatal(err)
			}
			if time.Since(began) > time.Second {
				t.Fatal("pending protocol dial did not cancel promptly")
			}
			next, err := StartRuntime([]byte("mode: direct\nipv6: false\nhosts: {next.velune.test: 127.0.0.1}\nrules: ['MATCH,DIRECT']\n"), t.TempDir(), "")
			if err != nil {
				t.Fatal(err)
			}
			if err := next.Stop(); err != nil {
				t.Fatal(err)
			}
		})
	}
}

func TestCustomTrustIsScopedBeforeProxyParsingAndResetForNextSource(t *testing.T) {
	certificate, _ := fixtureCertificate(t)
	block, _ := pem.Decode([]byte(certificate))
	leaf, err := x509.ParseCertificate(block.Bytes)
	if err != nil {
		t.Fatal(err)
	}
	fixture := newModernProtocolFixture(t, "hysteria2")
	fixture.certificate = certificate
	runtime := fixture.startRuntime(t, "")
	if _, err := leaf.Verify(x509.VerifyOptions{Roots: ca.GetCertPool(), DNSName: "velune.test"}); err != nil {
		t.Fatal("configured trust root was not loaded")
	}
	if err := runtime.Stop(); err != nil {
		t.Fatal(err)
	}
	if _, err := ValidateConfiguration([]byte("rules: ['MATCH,DIRECT']\n"), t.TempDir()); err != nil {
		t.Fatal(err)
	}
	if _, err := leaf.Verify(x509.VerifyOptions{Roots: ca.GetCertPool(), DNSName: "velune.test"}); err == nil {
		t.Fatal("previous source trust leaked into the next source")
	}
	if _, err := ValidateConfiguration([]byte("tls: {custom-certifactes: [invalid-certificate]}\nrules: ['MATCH,DIRECT']\n"), t.TempDir()); err == nil {
		t.Fatal("invalid custom trust was silently accepted")
	}
}
