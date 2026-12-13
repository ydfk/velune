package corebridge

import (
	"encoding/base64"
	"encoding/json"
	"fmt"
	"net/url"
	"strings"
	"testing"
)

func nodeVMessJSON(t *testing.T, fields map[string]any, encoding *base64.Encoding) string {
	t.Helper()
	encoded, err := json.Marshal(fields)
	if err != nil {
		t.Fatal(err)
	}
	return "vmess://" + encoding.EncodeToString(encoded)
}
func nodeVMessFields() map[string]any {
	return map[string]any{"v": "2", "ps": "合成 VMess", "add": "example.invalid", "port": "443", "id": nodeURIUUID, "aid": "0", "scy": "auto", "net": "tcp", "type": "none", "tls": ""}
}
func TestNodeURIVMessJSONAndAEADPreserveTransport(t *testing.T) {
	for _, encoding := range []*base64.Encoding{base64.RawStdEncoding, base64.StdEncoding, base64.RawURLEncoding, base64.URLEncoding} {
		for _, network := range []string{"tcp", "ws", "httpupgrade", "grpc", "http", "h2"} {
			t.Run(network, func(t *testing.T) {
				fields := nodeVMessFields()
				fields["net"] = network
				fields["tls"] = "tls"
				fields["sni"] = "tls.example.invalid"
				fields["fp"] = "firefox"
				fields["allowInsecure"] = true
				switch network {
				case "ws", "httpupgrade":
					fields["host"] = "ws.example.invalid"
					fields["path"] = "/ws?ed=1024&eh=Sec-WebSocket-Protocol&next=%2B"
				case "grpc":
					fields["path"] = "service"
				case "http", "h2":
					fields["host"] = "h2.example.invalid"
					fields["path"] = "/h2"
				}
				result := convertURIForTest(t, nodeVMessJSON(t, fields, encoding))
				node := uriNodes(t, result)[0]
				if node["type"] != "vmess" || node["uuid"] != nodeURIUUID || node["client-fingerprint"] != "firefox" || node["skip-cert-verify"] != true || !result.Nodes[0].SkipsCertificateVerification {
					t.Fatal("VMess TLS or credentials changed")
				}
				expected := network
				if network == "http" {
					expected = "h2"
				}
				if network == "httpupgrade" {
					expected = "ws"
				}
				if node["network"] != expected {
					t.Fatal("VMess transport changed")
				}
				if network == "ws" || network == "httpupgrade" {
					options := node["ws-opts"].(map[string]any)
					path, err := url.Parse(options["path"].(string))
					if err != nil {
						t.Fatal(err)
					}
					if path.Query().Get("next") != "+" || path.Query().Get("ed") != "" {
						t.Fatal("VMess early data path changed")
					}
					if network == "ws" && options["max-early-data"] != 1024 {
						t.Fatal("VMess early data lost")
					}
				}
			})
		}
	}
	for _, cipher := range []string{"auto", "none", "aes-128-gcm", "chacha20-poly1305"} {
		text := "vmess://" + nodeURIUUID + "@" + nodeURIServer + "?encryption=" + cipher + "&type=ws&path=%2Fws"
		node := uriNodes(t, convertURIForTest(t, text))[0]
		if node["cipher"] != cipher || node["uuid"] != nodeURIUUID || node["alterId"] != 0 {
			t.Fatal("VMess AEAD changed")
		}
	}
	fields := nodeVMessFields()
	fields["add"] = "[2001:db8::20]"
	fields["port"] = 443
	fields["aid"] = 0
	fields["v"] = 2
	if uriNodes(t, convertURIForTest(t, nodeVMessJSON(t, fields, base64.StdEncoding)))[0]["server"] != "2001:db8::20" {
		t.Fatal("VMess JSON IPv6 changed")
	}
	fields = nodeVMessFields()
	fields["type"] = "http"
	fields["host"] = "http.example.invalid"
	fields["path"] = "/"
	if uriNodes(t, convertURIForTest(t, nodeVMessJSON(t, fields, base64.StdEncoding)))[0]["network"] != "http" {
		t.Fatal("VMess HTTP header lost")
	}
}
func TestNodeURIModernOptionsPreserveDecodedAuthentication(t *testing.T) {
	password := "synthetic:+/%@# 密码"
	pin := strings.Repeat("ab", 32)
	cases := []struct {
		text, kind, password string
		insecure             bool
	}{
		{"hysteria2://" + url.User(password).String() + "@" + nodeURIServer + "?sni=tls.example.invalid&alpn=h3&up=100%20Mbps&down=10000&pinSHA256=" + pin, "hysteria2", password, false},
		{"hy2://" + url.User(password).String() + "@example.invalid?insecure=true&obfs=salamander&obfs-password=synthetic%2Bobfs", "hysteria2", password, true},
		{"hysteria2://" + url.UserPassword("synthetic-user", password).String() + "@[2001:db8::20]:443", "hysteria2", "synthetic-user:" + password, false},
		{"tuic://" + url.UserPassword(nodeURIUUID, password).String() + "@" + nodeURIServer + "?congestion_control=cubic&udp_relay_mode=native&alpn=h3&sni=tls.example.invalid", "tuic", password, false},
		{"tuic://" + url.UserPassword(nodeURIUUID, password).String() + "@" + nodeURIServer + "?congestion_control=bbr&udp_relay_mode=quic&allow_insecure=1", "tuic", password, true},
		{"anytls://" + url.User(password).String() + "@" + nodeURIServer + "?insecure=true&sni=tls.example.invalid&hpkp=" + pin, "anytls", password, true},
		{"anytls://" + url.User(password).String() + "@[2001:db8::20]:443?insecure=0", "anytls", password, false},
	}
	for index, test := range cases {
		t.Run(fmt.Sprint(index), func(t *testing.T) {
			result := convertURIForTest(t, test.text)
			node := uriNodes(t, result)[0]
			if node["type"] != test.kind || node["password"] != test.password || result.Nodes[0].SkipsCertificateVerification != test.insecure {
				t.Fatal("modern URI authentication or policy changed")
			}
			if test.kind == "anytls" {
				if _, exists := node["username"]; exists {
					t.Fatal("AnyTLS password duplicated as ignored username")
				}
			}
			if index == 1 && node["port"] != "443" && node["port"] != 443 {
				t.Fatal("Hysteria2 default port changed")
			}
			if index == 0 && (node["up"] != "100 Mbps" || node["fingerprint"] != pin) {
				t.Fatal("Hysteria2 options lost")
			}
		})
	}
}
func TestNodeURIExtendedRejectsDroppedAndAmbiguousFields(t *testing.T) {
	cases := []string{
		"vmess://" + nodeURIServer, "vmess://" + nodeURIUUID + "@" + nodeURIServer + "?type=ws&ed=private-marker",
		"vmess://" + nodeURIUUID + "@example.invalid", "vmess://" + nodeURIUUID + "@" + nodeURIServer + "?flow=xtls-rprx-vision",
		"vmess://" + nodeURIUUID + "@" + nodeURIServer + "?encryption=zero",
		"hy2://" + nodeURIServer, "hy2://secret@example.invalid:443,8443", "hy2://secret@" + nodeURIServer + "?obfs=unknown",
		"hy2://secret@" + nodeURIServer + "?obfs=salamander", "hy2://secret@" + nodeURIServer + "?obfs-password=unused",
		"hy2://secret@" + nodeURIServer + "?up=overflow", "hy2://secret@" + nodeURIServer + "?up=10000000000000000000%20Tbps",
		"hy2://secret@" + nodeURIServer + "?up=-1", "hy2://secret@" + nodeURIServer + "?up=1.5%20Mbps",
		"hy2://secret@" + nodeURIServer + "?pinSHA256=unknown", "hy2://secret@" + nodeURIServer + "?insecure=perhaps",
		"hy2://secret@" + nodeURIServer + "?auth=ignored", "hy2://secret@" + nodeURIServer + "?insecure=0&insecure=1",
		"tuic://secret@" + nodeURIServer, "tuic://not-uuid:secret@" + nodeURIServer,
		"tuic://" + nodeURIUUID + ":@" + nodeURIServer, "tuic://" + nodeURIUUID + ":secret@" + nodeURIServer + "?congestion_control=unknown",
		"tuic://" + nodeURIUUID + ":secret@" + nodeURIServer + "?udp_relay_mode=unknown",
		"tuic://" + nodeURIUUID + ":secret@" + nodeURIServer + "?disable_sni=true",
		"tuic://" + nodeURIUUID + ":secret@" + nodeURIServer + "?disable_sni=1&sni=ignored",
		"tuic://" + nodeURIUUID + ":secret@" + nodeURIServer + "?allow_insecure=perhaps",
		"anytls://" + nodeURIServer, "anytls://user:secret@" + nodeURIServer,
		"anytls://secret@" + nodeURIServer + "?hpkp=unknown", "anytls://secret@" + nodeURIServer + "?insecure=perhaps",
		"anytls://%FF@" + nodeURIServer, "trojan://%FF@" + nodeURIServer,
	}
	for _, raw := range []string{`{}`, `[]`, `{"id":"duplicate","id":"duplicate"}`, `{"id":null}`, `{"v":2} {}`} {
		cases = append(cases, "vmess://"+base64.RawStdEncoding.EncodeToString([]byte(raw)))
	}
	for _, mutation := range []struct {
		key   string
		value any
	}{
		{"add", "host?ignored"}, {"add", "host#ignored"}, {"add", "[not-an-ip]"}, {"port", "-1"}, {"port", 443.5}, {"port", 1e15}, {"aid", -1}, {"aid", 0.1}, {"aid", "65536"}, {"v", 3}, {"ps", nil},
		{"net", "unknown"}, {"type", "fake"}, {"type", "http"}, {"tls", "xtls"}, {"scy", "unknown"}, {"id", 123},
		{"host", "ignored"}, {"sni", "ignored"}, {"extra", map[string]any{"unknown": true}}, {"allowInsecure", true},
	} {
		fields := nodeVMessFields()
		if mutation.key == "type" && mutation.value == "http" {
			fields["net"] = "ws"
		}
		fields[mutation.key] = mutation.value
		cases = append(cases, nodeVMessJSON(t, fields, base64.StdEncoding))
	}
	for _, path := range []string{"/ws?ed=bad", "/ws?ed=1&ed=2", "/ws?ed=-1", "/ws?eh=%0Aheader", "/ws?%zz"} {
		fields := nodeVMessFields()
		fields["net"] = "ws"
		fields["path"] = path
		cases = append(cases, nodeVMessJSON(t, fields, base64.StdEncoding))
	}
	for index, text := range cases {
		t.Run(fmt.Sprint(index), func(t *testing.T) {
			encoded, err := ConvertNodeURIs([]byte(text), t.TempDir())
			if err == nil || len(encoded) != 0 {
				t.Fatal("lossy or ambiguous extended input accepted")
			}
		})
	}
}
