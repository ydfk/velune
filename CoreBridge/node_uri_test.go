package corebridge

import (
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"net/url"
	"strings"
	"testing"

	"go.yaml.in/yaml/v3"
)

const nodeURIUUID = "b76da8b5-2c12-44c9-b3b3-73df285fd889"
const nodeURIServer = "example.invalid:443"

func convertURIForTest(t *testing.T, text string) NodeURIConversion {
	t.Helper()
	encoded, err := ConvertNodeURIs([]byte(text), t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	var result NodeURIConversion
	if json.Unmarshal(encoded, &result) != nil {
		t.Fatal("invalid result JSON")
	}
	digest := sha256.Sum256([]byte(text))
	if result.SchemaVersion != 1 || result.SourceSHA256 != hex.EncodeToString(digest[:]) {
		t.Fatal("snapshot identity mismatch")
	}
	return result
}
func uriNodes(t *testing.T, result NodeURIConversion) []map[string]any {
	t.Helper()
	var document struct {
		Proxies []map[string]any `yaml:"proxies"`
		Rules   []string         `yaml:"rules"`
	}
	if yaml.Unmarshal([]byte(result.YAML), &document) != nil || len(document.Proxies) != len(result.Nodes) || len(document.Rules) != 1 || document.Rules[0] != "MATCH,Velune" {
		t.Fatal("invalid generated document")
	}
	return document.Proxies
}
func TestNodeURIMainstreamFormsAndTransportPreserveValues(t *testing.T) {
	password := "synthetic:+/%@# 密码"
	encodedCredential := base64.RawURLEncoding.EncodeToString([]byte("aes-128-gcm:" + password))
	key128 := base64.StdEncoding.EncodeToString([]byte("0123456789abcdef"))
	key256 := base64.StdEncoding.EncodeToString([]byte("0123456789abcdef0123456789abcdef"))
	reality := base64.RawURLEncoding.EncodeToString([]byte("0123456789abcdef0123456789abcdef"))
	cases := []struct {
		name, text, kind string
		insecure         bool
	}{
		{"ss-plain", "ss://" + url.UserPassword("aes-128-gcm", password).String() + "@" + nodeURIServer + "#Plain", "ss", false},
		{"ss-sip002", "ss://" + encodedCredential + "@" + nodeURIServer + "/#SIP002", "ss", false},
		{"ss-2022-128", "ss://" + url.UserPassword("2022-blake3-aes-128-gcm", key128).String() + "@" + nodeURIServer, "ss", false},
		{"ss-2022-256", "ss://" + url.UserPassword("2022-blake3-aes-256-gcm", key256).String() + "@" + nodeURIServer, "ss", false},
		{"ss-2022-chacha", "ss://" + url.UserPassword("2022-blake3-chacha20-poly1305", key256).String() + "@" + nodeURIServer, "ss", false},
		{"vless-tcp", "vless://" + nodeURIUUID + "@" + nodeURIServer + "?encryption=none", "vless", false},
		{"vless-tls-ws", "vless://" + nodeURIUUID + "@" + nodeURIServer + "?security=tls&type=ws&host=ws.example.invalid&path=%2Fweb%3Fa%3D%252B&ed=1024&eh=Sec-WebSocket-Protocol&allowInsecure=1", "vless", true},
		{"vless-tls-upgrade", "vless://" + nodeURIUUID + "@" + nodeURIServer + "?security=tls&type=httpupgrade&path=%2Fup&ed=0", "vless", false},
		{"vless-tls-grpc", "vless://" + nodeURIUUID + "@" + nodeURIServer + "?security=tls&type=grpc&serviceName=service", "vless", false},
		{"vless-h2", "vless://" + nodeURIUUID + "@" + nodeURIServer + "?security=tls&type=http&host=h2.example.invalid&path=%2Fh2", "vless", false},
		{"vless-http-header", "vless://" + nodeURIUUID + "@" + nodeURIServer + "?type=tcp&headerType=http&host=http.example.invalid&method=GET&path=%2F", "vless", false},
		{"vless-reality", "vless://" + nodeURIUUID + "@" + nodeURIServer + "?security=reality&pbk=" + reality + "&sid=ab12&flow=xtls-rprx-vision&sni=reality.example.invalid", "vless", false},
		{"trojan-tls", "trojan://" + url.User(password).String() + "@" + nodeURIServer + "?sni=tls.example.invalid&allowInsecure=false", "trojan", false},
		{"trojan-ws", "trojan://synthetic@" + nodeURIServer + "?type=ws&host=ws.example.invalid&path=%2Fws&allowInsecure=1", "trojan", true},
		{"trojan-upgrade", "trojan://synthetic@" + nodeURIServer + "?type=httpupgrade&host=up.example.invalid&path=%2Fup", "trojan", false},
		{"trojan-grpc", "trojan://synthetic@" + nodeURIServer + "?type=grpc&serviceName=service&fp=firefox", "trojan", false},
		{"ipv6", "vless://" + nodeURIUUID + "@[2001:db8::20]:443", "vless", false},
	}
	for _, encoding := range []*base64.Encoding{base64.RawStdEncoding, base64.StdEncoding, base64.RawURLEncoding, base64.URLEncoding} {
		cases = append(cases, struct {
			name, text, kind string
			insecure         bool
		}{"ss-legacy", "ss://" + encoding.EncodeToString([]byte("aes-128-gcm:"+password+"@"+nodeURIServer)) + "#Legacy", "ss", false})
	}
	for _, test := range cases {
		t.Run(test.name, func(t *testing.T) {
			result := convertURIForTest(t, test.text)
			nodes := uriNodes(t, result)
			if len(nodes) != 1 || nodes[0]["type"] != test.kind || result.Nodes[0].SkipsCertificateVerification != test.insecure {
				t.Fatal("type or certificate policy changed")
			}
			if strings.HasPrefix(test.name, "ss-") && !strings.HasPrefix(test.name, "ss-2022") && nodes[0]["password"] != password {
				t.Fatal("SS password changed")
			}
			if test.name == "trojan-tls" && nodes[0]["password"] != password {
				t.Fatal("Trojan password changed")
			}
			if test.name == "trojan-ws" || test.name == "trojan-upgrade" || test.name == "vless-tls-ws" {
				options := nodes[0]["ws-opts"].(map[string]any)
				headers := options["headers"].(map[string]any)
				expected := "ws.example.invalid"
				if test.name == "trojan-upgrade" {
					expected = "up.example.invalid"
				}
				if headers["Host"] != expected {
					t.Fatal("WebSocket Host lost")
				}
			}
			if test.name == "vless-tls-ws" {
				options := nodes[0]["ws-opts"].(map[string]any)
				if options["path"] != "/web?a=%2B" || options["max-early-data"] != 1024 {
					t.Fatal("WebSocket parameters changed")
				}
			}
		})
	}
}
func TestNodeURISSPluginValuesAndExplicitTLS(t *testing.T) {
	for _, test := range []struct {
		plugin, kind string
		tls          bool
	}{
		{"obfs-local;obfs=http;obfs-host=obfs.example.invalid", "obfs", false},
		{"simple-obfs;obfs=tls;obfs-host=obfs.example.invalid", "obfs", false},
		{"v2ray-plugin;mode=websocket;host=tls.example.invalid;path=/ws", "v2ray-plugin", false},
		{"v2ray-plugin;mode=websocket;host=ws.example.invalid;path=/ws;tls", "v2ray-plugin", true},
	} {
		text := "ss://aes-128-gcm:synthetic@" + nodeURIServer + "?plugin=" + url.QueryEscape(test.plugin)
		node := uriNodes(t, convertURIForTest(t, text))[0]
		if node["plugin"] != test.kind {
			t.Fatal("plugin kind changed")
		}
		if test.kind == "v2ray-plugin" && node["plugin-opts"].(map[string]any)["tls"] != test.tls {
			t.Fatal("plugin inferred TLS from hostname")
		}
	}
}
func TestNodeURIBatchNamesBase64AndAtomicFailure(t *testing.T) {
	names := []string{"DIRECT", "REJECT", "REJECT-DROP", "PASS", "PASS-RULE", "COMPATIBLE", "GLOBAL", "Velune", "same", "same (2)", "same", "节点\u0001\u202e", strings.Repeat("长", 100)}
	lines := []string{}
	for _, name := range names {
		lines = append(lines, "vless://"+nodeURIUUID+"@"+nodeURIServer+"#"+url.PathEscape(name))
	}
	text := " \n" + strings.Join(lines, "\r\n") + "\n"
	result := convertURIForTest(t, text)
	nodes := uriNodes(t, result)
	seen := map[string]bool{"DIRECT": true, "REJECT": true, "PASS-RULE": true, "Velune": true}
	for _, node := range nodes {
		name := node["name"].(string)
		if seen[name] || len(name) > 128 || strings.ContainsAny(name, "\u0001\u202e") {
			t.Fatal("invalid or duplicate name")
		}
		seen[name] = true
	}
	for _, encoding := range []*base64.Encoding{base64.StdEncoding, base64.RawStdEncoding, base64.URLEncoding, base64.RawURLEncoding} {
		encoded := encoding.EncodeToString([]byte(text))
		middle := len(encoded) / 2
		other := convertURIForTest(t, encoded[:middle]+"\n"+encoded[middle:])
		if len(other.Nodes) != len(nodes) {
			t.Fatal("base64 list lost nodes")
		}
	}
	encoded, err := ConvertNodeURIs([]byte(lines[0]+"\n\nhttps://example.invalid/private"), t.TempDir())
	var typed *NodeURIError
	if len(encoded) != 0 || !errors.As(err, &typed) || typed.Line != 3 || typed.Code != "unsupportedScheme" {
		t.Fatal("mixed input was partially accepted")
	}
}
