package corebridge

import (
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"net/netip"
	"net/url"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/metacubex/mihomo/component/nat"
	C "github.com/metacubex/mihomo/constant"
	LC "github.com/metacubex/mihomo/listener/config"
	"github.com/metacubex/mihomo/listener/shadowsocks"
	"github.com/metacubex/mihomo/listener/sing_vless"
	"github.com/metacubex/mihomo/listener/trojan"
	"go.yaml.in/yaml/v3"
)

func TestLocalProxyHTTPAndConnect(t *testing.T) {
	serve := http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) { fmt.Fprint(w, "velune-local") })
	plain := httptest.NewServer(serve)
	defer plain.Close()
	secure := httptest.NewTLSServer(serve)
	defer secure.Close()
	for _, origin := range []*httptest.Server{plain, secure} {
		instance, port, err := StartLocalProxy(staticConfiguration(), t.TempDir())
		if err != nil {
			t.Fatal(err)
		}
		defer instance.Stop()
		if instance.stack != nil || instance.flow != nil || port == 0 {
			t.Fatal("系统代理错误创建了隧道")
		}
		endpoint := fmt.Sprintf("127.0.0.1:%d", port)
		proxy := &url.URL{Scheme: "http", Host: endpoint}
		transport := origin.Client().Transport.(*http.Transport).Clone()
		transport.Proxy = http.ProxyURL(proxy)
		transport.DisableKeepAlives = true
		client := &http.Client{Transport: transport, Timeout: 4 * time.Second}
		response, err := client.Get(origin.URL)
		if err != nil {
			t.Fatal(err)
		}
		body, err := io.ReadAll(response.Body)
		response.Body.Close()
		if err != nil || string(body) != "velune-local" {
			t.Fatal("本机转发失败")
		}
		idle, err := net.DialTimeout("tcp", endpoint, time.Second)
		if err != nil {
			t.Fatal(err)
		}
		if err := instance.Stop(); err != nil {
			t.Fatal(err)
		}
		idle.Close()
		transport.CloseIdleConnections()
		if c, e := net.DialTimeout("tcp", endpoint, time.Second); e == nil {
			c.Close()
			t.Fatal("已停止端口仍在监听")
		}
	}
}

// 验证本地代理支持 T01 直连、T02 单节点（SS/VLESS/Trojan）与 T03 规则分流及模式切换。
func TestLocalProxyDirectNodeAndRuleRouting(t *testing.T) {
	var proxyHits atomic.Int32
	serve := http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		fmt.Fprint(w, "velune-routed")
	})
	origin := httptest.NewServer(serve)
	defer origin.Close()
	originAddr := netip.MustParseAddrPort(strings.TrimPrefix(origin.URL, "http://"))
	certificate, privateKey := fixtureCertificate(t)
	const testUUID = "b76da8b5-2c12-44c9-b3b3-73df285fd889"

	for _, variant := range []string{"ss-aes128gcm", "vless-tls", "trojan-tls"} {
		t.Run(variant, func(t *testing.T) {
			proxyHits.Store(0)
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
			backend := &countingBackend{table: nat.New(), hits: &proxyHits}
			proxyAddr := netip.MustParseAddrPort(listener.Addr().String())
			proxyConfig := map[string]any{"name": "node-a", "server": "127.0.0.1", "port": proxyAddr.Port(), "udp": true}
			var serverCloser io.Closer
			switch variant {
			case "ss-aes128gcm":
				proxyConfig["type"] = "ss"
				proxyConfig["cipher"] = "aes-128-gcm"
				proxyConfig["password"] = "synthetic-test-password"
				server, err := shadowsocks.New(LC.ShadowsocksServer{
					Enable: true, Listen: listener.Addr().String(), Password: "synthetic-test-password", Cipher: "aes-128-gcm", Udp: false,
				}, sockets, backend)
				if err != nil {
					t.Fatal(err)
				}
				serverCloser = server
			case "vless-tls":
				proxyConfig["type"] = "vless"
				proxyConfig["uuid"] = testUUID
				proxyConfig["tls"] = true
				proxyConfig["servername"] = "velune.test"
				proxyConfig["skip-cert-verify"] = false
				server, err := sing_vless.New(LC.VlessServer{
					Enable: true, Listen: listener.Addr().String(), Users: []LC.VlessUser{{Username: "test", UUID: testUUID}},
					Certificate: certificate, PrivateKey: privateKey,
				}, sockets, backend)
				if err != nil {
					t.Fatal(err)
				}
				serverCloser = server
			case "trojan-tls":
				proxyConfig["type"] = "trojan"
				proxyConfig["password"] = "synthetic-test-password"
				proxyConfig["tls"] = true
				proxyConfig["sni"] = "velune.test"
				proxyConfig["skip-cert-verify"] = false
				server, err := trojan.New(LC.TrojanServer{
					Enable: true, Listen: listener.Addr().String(), Users: []LC.TrojanUser{{Username: "test", Password: "synthetic-test-password"}},
					Certificate: certificate, PrivateKey: privateKey,
				}, sockets, backend)
				if err != nil {
					t.Fatal(err)
				}
				serverCloser = server
			}
			t.Cleanup(func() { _ = serverCloser.Close() })

			// 使用不同 hosts 区分直连、代理与拒绝规则，排除 HTTP 长连接复用。
			cfgBytes, err := yaml.Marshal(map[string]any{
				"mode":      "rule",
				"log-level": "silent",
				"proxies":   []any{proxyConfig},
				"proxy-groups": []any{
					map[string]any{"name": "PROXY", "type": "select", "proxies": []string{"node-a", "DIRECT"}},
				},
				"hosts": map[string]string{
					"direct.velune.test": "127.0.0.1",
					"proxy.velune.test":  "127.0.0.1",
					"reject.velune.test": "127.0.0.1",
				},
				"rules": []string{
					"DOMAIN,direct.velune.test,DIRECT",
					"DOMAIN,proxy.velune.test,PROXY",
					"DOMAIN,reject.velune.test,REJECT",
					"MATCH,DIRECT",
				},
				"tls": map[string]any{"custom-certifactes": []string{certificate}},
			})
			if err != nil {
				t.Fatal(err)
			}
			instance, port, err := StartLocalProxy(cfgBytes, t.TempDir())
			if err != nil {
				t.Fatal(err)
			}
			defer instance.Stop()

			proxyURL := &url.URL{Scheme: "http", Host: fmt.Sprintf("127.0.0.1:%d", port)}
			transport := &http.Transport{Proxy: http.ProxyURL(proxyURL), DisableKeepAlives: true}
			client := &http.Client{Transport: transport, Timeout: 4 * time.Second}
			defer transport.CloseIdleConnections()

			// 1. 规则模式：DIRECT 不经节点
			resp, err := client.Get(fmt.Sprintf("http://direct.velune.test:%d/", originAddr.Port()))
			if err != nil {
				t.Fatalf("DIRECT 请求失败: %v", err)
			}
			_, _ = io.ReadAll(resp.Body)
			resp.Body.Close()
			if proxyHits.Load() != 0 {
				t.Fatalf("DIRECT 误走代理节点: hits=%d", proxyHits.Load())
			}

			// 2. 规则模式：PROXY 经受控节点
			resp, err = client.Get(fmt.Sprintf("http://proxy.velune.test:%d/", originAddr.Port()))
			if err != nil {
				t.Fatalf("PROXY 请求失败: %v", err)
			}
			body, _ := io.ReadAll(resp.Body)
			resp.Body.Close()
			if string(body) != "velune-routed" || proxyHits.Load() != 1 {
				t.Fatalf("PROXY 未走受控节点: body=%q hits=%d", body, proxyHits.Load())
			}

			// 3. 规则模式：REJECT 拒绝连接（HTTP 代理可能返回错误或 502 Bad Gateway，绝不可返回 200）
			resp, err = client.Get(fmt.Sprintf("http://reject.velune.test:%d/", originAddr.Port()))
			if err == nil {
				body, _ := io.ReadAll(resp.Body)
				resp.Body.Close()
				if resp.StatusCode == http.StatusOK || strings.Contains(string(body), "velune-routed") {
					t.Fatalf("REJECT 规则未拦截请求，收到状态 %d", resp.StatusCode)
				}
			}

			// 4. 切换为全局模式并选中 node-a，原先 direct 域名也走节点
			if reply := instance.Command(ControlRequest{Command: "setMode", Mode: "global"}); reply.Error != "" {
				t.Fatalf("切换全局模式失败: %s", reply.Error)
			}
			if reply := instance.Command(ControlRequest{Command: "select", Group: "GLOBAL", Node: "node-a"}); reply.Error != "" {
				t.Fatalf("全局模式选择节点失败: %s", reply.Error)
			}
			resp, err = client.Get(fmt.Sprintf("http://direct.velune.test:%d/", originAddr.Port()))
			if err != nil {
				t.Fatalf("全局模式请求失败: %v", err)
			}
			_, _ = io.ReadAll(resp.Body)
			resp.Body.Close()
			if proxyHits.Load() != 2 {
				t.Fatalf("全局模式未走指定节点: hits=%d", proxyHits.Load())
			}

			// 5. 切换为直连模式，原先 proxy 域名不走节点
			if reply := instance.Command(ControlRequest{Command: "setMode", Mode: "direct"}); reply.Error != "" {
				t.Fatalf("切换直连模式失败: %s", reply.Error)
			}
			resp, err = client.Get(fmt.Sprintf("http://proxy.velune.test:%d/", originAddr.Port()))
			if err != nil {
				t.Fatalf("直连模式请求失败: %v", err)
			}
			_, _ = io.ReadAll(resp.Body)
			resp.Body.Close()
			if proxyHits.Load() != 2 {
				t.Fatalf("直连模式误走代理节点: hits=%d", proxyHits.Load())
			}
		})
	}
}

type countingBackend struct {
	table C.NatTable
	hits  *atomic.Int32
}

func (b *countingBackend) NatTable() C.NatTable { return b.table }

func (b *countingBackend) HandleTCPConn(conn net.Conn, metadata *C.Metadata) {
	b.hits.Add(1)
	defer conn.Close()
	target, err := net.DialTimeout("tcp", metadata.RemoteAddress(), 3*time.Second)
	if err != nil {
		return
	}
	defer target.Close()
	go func() { _, _ = io.Copy(target, conn) }()
	_, _ = io.Copy(conn, target)
}

func (b *countingBackend) HandleUDPPacket(packet C.UDPPacket, _ *C.Metadata) {
	packet.Drop()
}

func TestLocalProxyCustomPortConflictAndSOCKS5(t *testing.T) {
	origin := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		fmt.Fprint(w, "mixed-ok")
	}))
	defer origin.Close()

	// 先占一个空闲端口确认 ErrPortInUse 返回。
	occupied, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer occupied.Close()
	busyPort := occupied.Addr().(*net.TCPAddr).Port
	if _, _, err := StartLocalProxyWithOptions(staticConfiguration(), t.TempDir(), busyPort, false); err != ErrPortInUse {
		t.Fatalf("expected ErrPortInUse, got %v", err)
	}
	occupied.Close()

	instance, actualPort, err := StartLocalProxyWithOptions(staticConfiguration(), t.TempDir(), busyPort, false)
	if err != nil {
		t.Fatal(err)
	}
	defer instance.Stop()
	if actualPort != busyPort {
		t.Fatalf("expected port %d, got %d", busyPort, actualPort)
	}

	// 验证同端口 SOCKS5 握手（NO AUTH）。
	conn, err := net.DialTimeout("tcp4", fmt.Sprintf("127.0.0.1:%d", actualPort), time.Second)
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()
	conn.SetDeadline(time.Now().Add(2 * time.Second))
	if _, err := conn.Write([]byte{0x05, 0x01, 0x00}); err != nil {
		t.Fatal(err)
	}
	reply := make([]byte, 2)
	if _, err := io.ReadFull(conn, reply); err != nil {
		t.Fatalf("SOCKS5 handshake failed: %v", err)
	}
	if reply[0] != 0x05 || reply[1] != 0x00 {
		t.Fatalf("unexpected SOCKS5 reply: %v", reply)
	}
}
