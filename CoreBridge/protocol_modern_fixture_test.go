package corebridge

import (
	"bytes"
	"context"
	"crypto/rand"
	"encoding/base64"
	"errors"
	"fmt"
	"io"
	"net"
	"net/netip"
	"sync/atomic"
	"syscall"
	"testing"
	"time"

	"github.com/metacubex/mihomo/component/nat"
	C "github.com/metacubex/mihomo/constant"
	LC "github.com/metacubex/mihomo/listener/config"
	"github.com/metacubex/mihomo/listener/sing_hysteria2"
	"github.com/metacubex/mihomo/listener/sing_shadowsocks"
	"github.com/metacubex/mihomo/listener/tuic"
	"go.yaml.in/yaml/v3"
)

const modernFixtureUUID = "b76da8b5-2c12-44c9-b3b3-73df285fd889"
const modernFixturePassword = "synthetic-modern-password"

type modernProtocolBackend struct {
	echoBackend
	forwarded atomic.Int64
}

func (b *modernProtocolBackend) HandleTCPConn(conn net.Conn, metadata *C.Metadata) {
	b.forwarded.Add(1)
	b.echoBackend.HandleTCPConn(conn, metadata)
}
func (b *modernProtocolBackend) HandleUDPPacket(packet C.UDPPacket, metadata *C.Metadata) {
	b.forwarded.Add(1)
	b.echoBackend.HandleUDPPacket(packet, metadata)
}

type modernProtocolFixture struct {
	variant                           string
	sockets                           *fixtureSockets
	address                           netip.AddrPort
	certificate, privateKey, password string
	backend                           *modernProtocolBackend
}

func newModernProtocolFixture(t *testing.T, variant string) *modernProtocolFixture {
	t.Helper()
	var tcp net.Listener
	var udp net.PacketConn
	for attempt := 0; attempt < 16; attempt++ {
		var err error
		tcp, err = net.Listen("tcp4", "127.0.0.1:0")
		if err != nil {
			t.Fatal(err)
		}
		udp, err = net.ListenPacket("udp4", tcp.Addr().String())
		if err == nil {
			break
		}
		_ = tcp.Close()
		if !errors.Is(err, syscall.EADDRINUSE) {
			t.Fatal(err)
		}
	}
	if udp == nil {
		t.Fatal("could not reserve paired loopback sockets")
	}
	t.Cleanup(func() { tcp.Close(); udp.Close() })
	cert, key := fixtureCertificate(t)
	f := &modernProtocolFixture{variant: variant, sockets: &fixtureSockets{tcp, udp},
		address: netip.MustParseAddrPort(tcp.Addr().String()), certificate: cert, privateKey: key,
		password: modernFixturePassword, backend: &modernProtocolBackend{echoBackend: echoBackend{nat.New()}}}
	if f.isSS() {
		f.password = randomModernKey(t, f.keySize())
	}
	return f
}
func (f *modernProtocolFixture) isSS() bool { return len(f.variant) >= 5 && f.variant[:5] == "2022-" }
func (f *modernProtocolFixture) isHysteria() bool {
	return f.variant == "hysteria2" || f.variant == "hysteria2-salamander"
}
func (f *modernProtocolFixture) keySize() int {
	if f.variant == "2022-blake3-aes-128-gcm" {
		return 16
	}
	return 32
}
func randomModernKey(t *testing.T, count int) string {
	t.Helper()
	key := make([]byte, count)
	if _, err := rand.Read(key); err != nil {
		t.Fatal(err)
	}
	return base64.StdEncoding.EncodeToString(key)
}
func (f *modernProtocolFixture) proxy() map[string]any {
	proxy := map[string]any{"name": "fixture", "server": "127.0.0.1", "port": f.address.Port(), "udp": true, "password": f.password}
	switch {
	case f.isSS():
		proxy["type"] = "ss"
		proxy["cipher"] = f.variant
	case f.isHysteria():
		proxy["type"] = "hysteria2"
		if f.variant == "hysteria2-salamander" {
			proxy["obfs"] = "salamander"
			proxy["obfs-password"] = "synthetic-obfuscation"
		}
	default:
		proxy["type"] = "tuic"
		proxy["uuid"] = modernFixtureUUID
		proxy["udp-relay-mode"] = "native"
		if f.variant == "tuic-v5-quic" {
			proxy["udp-relay-mode"] = "quic"
		}
		proxy["congestion-controller"] = "cubic"
		proxy["reduce-rtt"] = false
		proxy["request-timeout"] = 1500
	}
	if !f.isSS() {
		proxy["sni"] = "velune.test"
		proxy["skip-cert-verify"] = false
		proxy["alpn"] = []string{"h3"}
	}
	return proxy
}
func (f *modernProtocolFixture) startServer(t *testing.T) {
	t.Helper()
	var server io.Closer
	var err error
	switch {
	case f.isSS():
		server, err = sing_shadowsocks.New(LC.ShadowsocksServer{Enable: true, Listen: f.address.String(), Cipher: f.variant, Password: f.password, Udp: true}, f.sockets, f.backend)
	case f.isHysteria():
		options := LC.Hysteria2Server{Enable: true, Listen: f.address.String(), Users: map[string]string{"synthetic": f.password}, Certificate: f.certificate, PrivateKey: f.privateKey, ALPN: []string{"h3"}}
		if f.variant == "hysteria2-salamander" {
			options.Obfs = "salamander"
			options.ObfsPassword = "synthetic-obfuscation"
		}
		server, err = sing_hysteria2.New(options, f.sockets, f.backend)
	default:
		server, err = tuic.New(LC.TuicServer{Enable: true, Listen: f.address.String(), Users: map[string]string{modernFixtureUUID: f.password}, Certificate: f.certificate, PrivateKey: f.privateKey, ALPN: []string{"h3"}, CongestionController: "cubic"}, f.sockets, f.backend)
	}
	if err != nil {
		t.Fatalf("create local protocol service: %v", err)
	}
	t.Cleanup(func() { server.Close() })
}
func (f *modernProtocolFixture) startRuntime(t *testing.T, mutation string) *Runtime {
	t.Helper()
	proxy := f.proxy()
	root := f.certificate
	switch mutation {
	case "wrong-password":
		proxy["password"] = "synthetic-wrong-password"
		if f.isSS() {
			proxy["password"] = randomModernKey(t, f.keySize())
		}
	case "wrong-server-name":
		proxy["sni"] = "wrong.velune.test"
	case "untrusted-certificate":
		root, _ = fixtureCertificate(t)
	}
	source, err := yaml.Marshal(map[string]any{"mode": "rule", "log-level": "silent", "ipv6": true,
		"proxies": []any{proxy}, "rules": []string{"MATCH,fixture"},
		"tls": map[string]any{"custom-certifactes": []string{root}}})
	if err != nil {
		t.Fatal("could not encode synthetic protocol configuration")
	}
	runtime, err := StartRuntime(source, t.TempDir(), "")
	if err != nil {
		t.Fatalf("start local protocol runtime: %v", err)
	}
	t.Cleanup(func() { runtime.Stop() })
	return runtime
}

// 从虚拟 IP 栈发出真实流量；目标是保留测试网段，只有本地协议服务收到后端回调。
func modernProtocolEcho(t *testing.T, client interface {
	DialTCP(context.Context, string, netip.AddrPort, netip.AddrPort) (net.Conn, error)
	DialUDP(context.Context, string, netip.AddrPort, netip.AddrPort) (net.Conn, error)
}, transport string, accepted bool, destination netip.AddrPort) {
	t.Helper()
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	network := transport + "4"
	if destination.Addr().Is6() {
		network = transport + "6"
	}
	var conn net.Conn
	var err error
	if transport == "tcp" {
		conn, err = client.DialTCP(ctx, network, netip.AddrPort{}, destination)
	} else {
		conn, err = client.DialUDP(ctx, network, netip.AddrPort{}, destination)
	}
	if err != nil {
		if accepted {
			t.Fatalf("dial packet-flow client: %v", err)
		}
		return
	}
	defer conn.Close()
	deadline := 3 * time.Second
	if !accepted {
		deadline = 700 * time.Millisecond
	}
	if err := conn.SetDeadline(time.Now().Add(deadline)); err != nil {
		t.Fatal(err)
	}
	for _, size := range []int{37, 4096} {
		message := bytes.Repeat([]byte{byte(size % 251)}, size)
		if _, err = conn.Write(message); err != nil {
			if accepted {
				t.Fatalf("write %s %d bytes: %v", transport, size, err)
			}
			return
		}
		response := make([]byte, len(message))
		_, err = io.ReadFull(conn, response)
		if !accepted {
			if err == nil {
				t.Fatal("rejected peer forwarded an echo payload")
			}
			return
		}
		if err != nil || !bytes.Equal(message, response) {
			t.Fatal(fmt.Sprintf("protocol echo mismatch: %s %d bytes (%v)", transport, size, err))
		}
	}
}
