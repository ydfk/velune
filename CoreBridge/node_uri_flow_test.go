package corebridge

import (
	"encoding/base64"
	"io"
	"net"
	"net/netip"
	"net/url"
	"strconv"
	"testing"

	"github.com/metacubex/mihomo/component/nat"
	"github.com/metacubex/mihomo/listener/anytls"
	LC "github.com/metacubex/mihomo/listener/config"
	"github.com/metacubex/mihomo/listener/shadowsocks"
	"github.com/metacubex/mihomo/listener/sing_vless"
	"github.com/metacubex/mihomo/listener/sing_vmess"
	"github.com/metacubex/mihomo/listener/trojan"
	"go.yaml.in/yaml/v3"
)

// 将 URI 生成的节点和默认选择组直接用于真实本机服务；只额外注入测试 CA 和双栈开关。
func TestNodeURIConversionOverPacketFlow(t *testing.T) {
	certificate, privateKey := fixtureCertificate(t)
	const password = "synthetic-uri-flow-password"
	for _, kind := range []string{"ss", "vless", "trojan", "vmess-json", "vmess-aead", "anytls"} {
		t.Run(kind, func(t *testing.T) {
			tcp, err := net.Listen("tcp4", "127.0.0.1:0")
			if err != nil {
				t.Fatal(err)
			}
			t.Cleanup(func() { tcp.Close() })
			udp, err := net.ListenPacket("udp4", tcp.Addr().String())
			if err != nil {
				t.Fatal(err)
			}
			t.Cleanup(func() { udp.Close() })
			sockets := &fixtureSockets{tcp, udp}
			address := netip.MustParseAddrPort(tcp.Addr().String())
			var text string
			switch kind {
			case "ss":
				text = "ss://" + url.UserPassword("aes-128-gcm", password).String() + "@" + address.String() + "#SS"
			case "vless":
				text = "vless://" + nodeURIUUID + "@" + address.String() + "?security=tls&sni=velune.test#VLESS"
			case "trojan":
				text = "trojan://" + url.User(password).String() + "@" + address.String() + "?sni=velune.test#Trojan"
			case "vmess-json":
				fields := nodeVMessFields()
				fields["add"] = "127.0.0.1"
				fields["port"] = strconv.Itoa(int(address.Port()))
				fields["tls"] = "tls"
				fields["sni"] = "velune.test"
				fields["fp"] = "firefox"
				text = nodeVMessJSON(t, fields, base64.StdEncoding)
			case "vmess-aead":
				text = "vmess://" + nodeURIUUID + "@" + address.String() + "?security=tls&sni=velune.test#VMess"
			case "anytls":
				text = "anytls://" + url.User(password).String() + "@" + address.String() + "?sni=velune.test#AnyTLS"
			}
			result := convertURIForTest(t, text)
			var document map[string]any
			if yaml.Unmarshal([]byte(result.YAML), &document) != nil {
				t.Fatal("invalid YAML")
			}
			document["ipv6"] = true
			document["tls"] = map[string]any{"custom-certifactes": []string{certificate}}
			content, err := yaml.Marshal(document)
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
			switch kind {
			case "ss":
				server, err = shadowsocks.New(LC.ShadowsocksServer{Enable: true, Listen: address.String(), Cipher: "aes-128-gcm", Password: password, Udp: true}, sockets, backend)
			case "vless":
				server, err = sing_vless.New(LC.VlessServer{Enable: true, Listen: address.String(), Users: []LC.VlessUser{{Username: "synthetic", UUID: nodeURIUUID}}, Certificate: certificate, PrivateKey: privateKey, AllowInsecure: true}, sockets, backend)
			case "trojan":
				server, err = trojan.New(LC.TrojanServer{Enable: true, Listen: address.String(), Users: []LC.TrojanUser{{Username: "synthetic", Password: password}}, Certificate: certificate, PrivateKey: privateKey}, sockets, backend)
			case "vmess-json", "vmess-aead":
				server, err = sing_vmess.New(LC.VmessServer{Enable: true, Listen: address.String(), Users: []LC.VmessUser{{Username: "synthetic", UUID: nodeURIUUID, AlterID: 0}}, Certificate: certificate, PrivateKey: privateKey}, sockets, backend)
			case "anytls":
				server, err = anytls.New(LC.AnyTLSServer{Enable: true, Listen: address.String(), Users: map[string]string{"synthetic": password}, Certificate: certificate, PrivateKey: privateKey}, sockets, backend)
			}
			if err != nil {
				t.Fatal(err)
			}
			t.Cleanup(func() { server.Close() })
			client := connectedClient(t, runtime)
			for _, target := range []string{"192.0.2.20:443", "[2001:db8::20]:443"} {
				for _, transport := range []string{"tcp", "udp"} {
					t.Run(transport+"/"+target, func(t *testing.T) { modernProtocolEcho(t, client, transport, true, netip.MustParseAddrPort(target)) })
				}
			}
		})
	}
}
func TestNodeURISS2022ConversionOverPacketFlow(t *testing.T) {
	for _, cipher := range []string{"2022-blake3-aes-128-gcm", "2022-blake3-aes-256-gcm", "2022-blake3-chacha20-poly1305"} {
		t.Run(cipher, func(t *testing.T) {
			fixture := newModernProtocolFixture(t, cipher)
			result := convertURIForTest(t, "ss://"+url.UserPassword(cipher, fixture.password).String()+"@"+fixture.address.String())
			var document map[string]any
			if yaml.Unmarshal([]byte(result.YAML), &document) != nil {
				t.Fatal("invalid YAML")
			}
			document["ipv6"] = true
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
				t.Fatal("converted SS2022 client did not reach both service transports")
			}
		})
	}
}
