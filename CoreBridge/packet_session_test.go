package corebridge

import (
	"bufio"
	"crypto/x509"
	"encoding/pem"
	"fmt"
	"io"
	"net"
	"net/netip"
	"strings"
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

// 模拟空闲长连接服务端：收到请求后既不回包也不主动关闭，验证 Stop() 会主动断开远端连接而不死锁。
func TestRuntimeStopClosesIdleEstablishedTCPConnectionsPromptly(t *testing.T) {
	listener, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = listener.Close() })

	connected := make(chan struct{}, 1)
	doneAccept := make(chan struct{})
	t.Cleanup(func() { close(doneAccept) })
	go func() {
		conn, acceptErr := listener.Accept()
		if acceptErr != nil {
			return
		}
		defer conn.Close()
		buf := make([]byte, 16)
		if n, readErr := conn.Read(buf); readErr == nil && string(buf[:n]) == "ping" {
			connected <- struct{}{}
		}
		// 保持远端连接打开且沉默，直到测试清理阶段。
		<-doneAccept
	}()

	cfg := []byte("mode: rule\nrules:\n  - MATCH,DIRECT\n")
	runtime, proxyPort, err := StartLocalProxy(cfg, t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = runtime.Stop() })

	client, err := net.DialTimeout("tcp4", fmt.Sprintf("127.0.0.1:%d", proxyPort), 2*time.Second)
	if err != nil {
		t.Fatal(err)
	}
	defer client.Close()
	if err := client.SetDeadline(time.Now().Add(2 * time.Second)); err != nil {
		t.Fatal(err)
	}
	connectReq := fmt.Sprintf("CONNECT %s HTTP/1.1\r\nHost: %s\r\n\r\n", listener.Addr().String(), listener.Addr().String())
	if _, err := io.WriteString(client, connectReq); err != nil {
		t.Fatal(err)
	}
	reader := bufio.NewReader(client)
	statusLine, err := reader.ReadString('\n')
	if err != nil || !strings.Contains(statusLine, "200") {
		t.Fatalf("HTTP CONNECT 隧道建立失败: %q err=%v", statusLine, err)
	}
	for {
		line, readErr := reader.ReadString('\n')
		if readErr != nil {
			t.Fatalf("读取 CONNECT 响应头失败: %v", readErr)
		}
		if line == "\r\n" {
			break
		}
	}
	if _, err := io.WriteString(client, "ping"); err != nil {
		t.Fatal(err)
	}
	select {
	case <-connected:
	case <-time.After(2 * time.Second):
		t.Fatal("测试请求未到达空闲 TCP 服务端")
	}

	began := time.Now()
	if err := runtime.Stop(); err != nil {
		t.Fatalf("Stop() 失败: %v", err)
	}
	if elapsed := time.Since(began); elapsed > time.Second {
		t.Fatalf("Stop() 未及时断开空闲长连接，耗时 %v", elapsed)
	}

	// 验证排空后 BeginPacketSession 可干净重启。
	next, _, err := StartLocalProxy(cfg, t.TempDir())
	if err != nil {
		t.Fatalf("Stop() 后重启运行时失败: %v", err)
	}
	if err := next.Stop(); err != nil {
		t.Fatalf("重启后的运行时 Stop() 失败: %v", err)
	}
}
