package corebridge

import (
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/pem"
	"io"
	"math/big"
	"net"
	"net/netip"
	"testing"
	"time"

	"github.com/metacubex/mihomo/component/nat"
	C "github.com/metacubex/mihomo/constant"
	LC "github.com/metacubex/mihomo/listener/config"
	"github.com/metacubex/mihomo/listener/shadowsocks"
	"github.com/metacubex/mihomo/listener/sing_vless"
	"github.com/metacubex/mihomo/listener/sing_vmess"
	"github.com/metacubex/mihomo/listener/trojan"
	"go.yaml.in/yaml/v3"
)

type echoBackend struct{ table C.NatTable }

func (b *echoBackend) NatTable() C.NatTable { return b.table }
func (b *echoBackend) HandleTCPConn(conn net.Conn, _ *C.Metadata) {
	defer conn.Close()
	_, _ = io.Copy(conn, conn)
}
func (b *echoBackend) HandleUDPPacket(packet C.UDPPacket, metadata *C.Metadata) {
	defer packet.Drop()
	_, _ = packet.WriteBack(packet.Data(), metadata.UDPAddr())
}

// 预先保留本地 socket，再加载客户端内核，避免选择空闲端口的竞争窗口。
type fixtureSockets struct {
	tcp net.Listener
	udp net.PacketConn
}

func (f *fixtureSockets) Listen(context.Context, string, string) (net.Listener, error) {
	return f.tcp, nil
}
func (f *fixtureSockets) ListenPacket(context.Context, string, string) (net.PacketConn, error) {
	return f.udp, nil
}

func fixtureCertificate(t *testing.T) (string, string) {
	t.Helper()
	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	template := &x509.Certificate{
		SerialNumber: big.NewInt(1), Subject: pkix.Name{CommonName: "velune.test"}, DNSNames: []string{"velune.test"},
		NotBefore: time.Now().Add(-time.Hour), NotAfter: time.Now().Add(time.Hour),
		KeyUsage:    x509.KeyUsageDigitalSignature | x509.KeyUsageCertSign,
		ExtKeyUsage: []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth}, IsCA: true, BasicConstraintsValid: true,
	}
	cert, err := x509.CreateCertificate(rand.Reader, template, template, &key.PublicKey, key)
	if err != nil {
		t.Fatal(err)
	}
	private, err := x509.MarshalPKCS8PrivateKey(key)
	if err != nil {
		t.Fatal(err)
	}
	return string(pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: cert})), string(pem.EncodeToMemory(&pem.Block{Type: "PRIVATE KEY", Bytes: private}))
}

func TestMainstreamProtocolsOverPacketFlow(t *testing.T) {
	certificate, privateKey := fixtureCertificate(t)
	const uuid = "b76da8b5-2c12-44c9-b3b3-73df285fd889"
	for _, variant := range []string{"ss-aes128gcm", "vless-tcp", "vless-tls", "trojan-tls", "vmess-tcp"} {
		t.Run(variant, func(t *testing.T) {
			listener, err := net.Listen("tcp4", "127.0.0.1:0")
			if err != nil {
				t.Fatal(err)
			}
			udp, err := net.ListenPacket("udp4", listener.Addr().String())
			if err != nil {
				listener.Close()
				t.Fatal(err)
			}
			sockets := &fixtureSockets{listener, udp}
			t.Cleanup(func() { listener.Close(); udp.Close() })
			address := netip.MustParseAddrPort(listener.Addr().String())
			proxy := map[string]any{"name": "fixture", "server": "127.0.0.1", "port": address.Port(), "udp": true}
			switch variant {
			case "ss-aes128gcm":
				proxy["type"] = "ss"
				proxy["cipher"] = "aes-128-gcm"
				proxy["password"] = "synthetic-test-password"
			case "vless-tcp", "vless-tls":
				proxy["type"] = "vless"
				proxy["uuid"] = uuid
			case "trojan-tls":
				proxy["type"] = "trojan"
				proxy["password"] = "synthetic-test-password"
			case "vmess-tcp":
				proxy["type"] = "vmess"
				proxy["uuid"] = uuid
				proxy["alterId"] = 0
				proxy["cipher"] = "auto"
			}
			if variant == "vless-tls" || variant == "trojan-tls" {
				proxy["tls"] = true
				proxy["servername"] = "velune.test"
				proxy["sni"] = "velune.test"
				proxy["skip-cert-verify"] = false
			}
			content, err := yaml.Marshal(map[string]any{
				"mode": "rule", "log-level": "silent", "ipv6": true,
				"proxies": []any{proxy}, "rules": []string{"MATCH,fixture"},
				"tls": map[string]any{"custom-certifactes": []string{certificate}},
			})
			if err != nil {
				t.Fatal(err)
			}
			runtime, err := StartRuntime(content, t.TempDir(), "")
			if err != nil {
				t.Fatal(err)
			}
			t.Cleanup(func() { runtime.Stop() })
			backend := &echoBackend{nat.New()}
			var server io.Closer
			switch variant {
			case "ss-aes128gcm":
				server, err = shadowsocks.New(LC.ShadowsocksServer{Enable: true, Listen: address.String(), Cipher: "aes-128-gcm", Password: "synthetic-test-password", Udp: true}, sockets, backend)
			case "vless-tcp", "vless-tls":
				options := LC.VlessServer{Enable: true, Listen: address.String(), Users: []LC.VlessUser{{Username: "test", UUID: uuid}}, AllowInsecure: true}
				if variant == "vless-tls" {
					options.Certificate = certificate
					options.PrivateKey = privateKey
				}
				server, err = sing_vless.New(options, sockets, backend)
			case "trojan-tls":
				server, err = trojan.New(LC.TrojanServer{Enable: true, Listen: address.String(), Users: []LC.TrojanUser{{Username: "test", Password: "synthetic-test-password"}}, Certificate: certificate, PrivateKey: privateKey}, sockets, backend)
			case "vmess-tcp":
				server, err = sing_vmess.New(LC.VmessServer{Enable: true, Listen: address.String(), Users: []LC.VmessUser{{Username: "test", UUID: uuid, AlterID: 0}}}, sockets, backend)
			}
			if err != nil {
				t.Fatal(err)
			}
			t.Cleanup(func() { server.Close() })
			client := connectedClient(t, runtime)
			for _, transport := range []string{"tcp", "udp"} {
				t.Run(transport, func(t *testing.T) {
					ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
					defer cancel()
					destination := netip.MustParseAddrPort("192.0.2.20:443")
					var conn net.Conn
					if transport == "tcp" {
						conn, err = client.DialTCP(ctx, "tcp4", netip.AddrPort{}, destination)
					} else {
						conn, err = client.DialUDP(ctx, "udp4", netip.AddrPort{}, destination)
					}
					if err != nil {
						t.Fatal(err)
					}
					defer conn.Close()
					conn.SetDeadline(time.Now().Add(5 * time.Second))
					message := []byte("velune end-to-end " + variant + " " + transport)
					if _, err = conn.Write(message); err != nil {
						t.Fatal(err)
					}
					response := make([]byte, len(message))
					if _, err = io.ReadFull(conn, response); err != nil {
						t.Fatal(err)
					}
					if string(response) != string(message) {
						t.Fatal("protocol payload mismatch")
					}
				})
			}
		})
	}
}
