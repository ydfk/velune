package corebridge

import (
	"bufio"
	"context"
	"errors"
	"fmt"
	"net"
	"net/netip"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/metacubex/mihomo/listener/sing_tun"
	tun "github.com/metacubex/sing-tun"
	"github.com/metacubex/sing/common/buf"
	M "github.com/metacubex/sing/common/metadata"
	N "github.com/metacubex/sing/common/network"
	"github.com/miekg/dns"
)

func TestOldStackCallbacksCannotBorrowTheNewPacketSession(t *testing.T) {
	previous, err := StartRuntime(staticConfiguration(), t.TempDir(), "")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { previous.Stop() })
	// 不设置底层处理器：旧回调必须在访问任何新配置前被拒绝。
	handler := &packetSessionStackHandler{session: previous.packetSession}
	if err := previous.Stop(); err != nil {
		t.Fatal(err)
	}
	next, err := StartRuntime([]byte("mode: direct\nipv6: false\nrules: ['MATCH,DIRECT']\n"), t.TempDir(), "")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { next.Stop() })
	first, second := net.Pipe()
	defer second.Close()
	if err := second.SetReadDeadline(time.Now().Add(time.Second)); err != nil {
		t.Fatal(err)
	}
	if err := handler.NewConnection(context.Background(), first, M.Metadata{}); !errors.Is(err, net.ErrClosed) {
		t.Fatal("old TCP callback was accepted")
	}
	if _, err := second.Read(make([]byte, 1)); err == nil {
		t.Fatal("old TCP stream was not closed")
	}
	input := buf.NewSize(32)
	if _, err := input.WriteString("late packet"); err != nil {
		t.Fatal(err)
	}
	initialized := false
	handler.NewPacket(context.Background(), netip.AddrPort{}, input, M.Metadata{}, func(N.PacketConn) N.PacketWriter { initialized = true; return nil })
	if initialized || input.Len() != 0 {
		t.Fatal("old UDP callback retained its input or initialized a writer")
	}
	handler.NewError(context.Background(), net.ErrClosed)
	if _, err := handler.PrepareConnection("icmp", M.Socksaddr{}, M.Socksaddr{}, nil, time.Second); !errors.Is(err, tun.ErrDrop) {
		t.Fatal("old preparation callback was accepted")
	}
}

func TestPacketSessionCancelsPendingDNSBeforeRestart(t *testing.T) {
	sockets := newModernProtocolFixture(t, "hysteria2")
	source := []byte(fmt.Sprintf("mode: rule\ndns:\n  enable: true\n  enhanced-mode: redir-host\n  nameserver: ['udp://%s']\nrules: ['MATCH,DIRECT']\n", sockets.address))
	runtime, err := StartRuntime(source, t.TempDir(), "")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { runtime.Stop() })
	client := connectedClient(t, runtime)
	conn, err := client.DialUDP(t.Context(), "udp4", netip.AddrPort{}, netip.MustParseAddrPort("198.18.0.2:53"))
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()
	message := new(dns.Msg)
	message.SetQuestion("pending-session.velune.test.", dns.TypeA)
	data, err := message.Pack()
	if err != nil {
		t.Fatal(err)
	}
	if _, err := conn.Write(data); err != nil {
		t.Fatal(err)
	}
	if err := sockets.sockets.udp.SetReadDeadline(time.Now().Add(2 * time.Second)); err != nil {
		t.Fatal(err)
	}
	incoming := make([]byte, 4096)
	count, _, err := sockets.sockets.udp.ReadFrom(incoming)
	if err != nil {
		t.Fatal("DNS query did not reach the controlled blackhole")
	}
	observed := new(dns.Msg)
	if observed.Unpack(incoming[:count]) != nil || len(observed.Question) != 1 || observed.Question[0].Name != "pending-session.velune.test." {
		t.Fatal("unexpected DNS request")
	}
	began := time.Now()
	if err := runtime.Stop(); err != nil {
		t.Fatal(err)
	}
	if time.Since(began) > time.Second {
		t.Fatal("pending DNS did not cancel promptly")
	}
	next, err := StartRuntime(staticConfiguration(), t.TempDir(), "")
	if err != nil {
		t.Fatal(err)
	}
	if err := next.Stop(); err != nil {
		t.Fatal(err)
	}
}

func TestPacketSessionDNSConcurrencyLimitDropsAndReleasesInput(t *testing.T) {
	runtime, err := StartRuntime(staticConfiguration(), t.TempDir(), "")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { runtime.Stop() })
	destination := netip.MustParseAddrPort("198.18.0.2:53")
	handler := &packetSessionStackHandler{session: runtime.packetSession, dnsSlots: make(chan struct{}, 64),
		ListenerHandler: &sing_tun.ListenerHandler{DnsAddrPorts: []netip.AddrPort{destination}}}
	for range 64 {
		handler.dnsSlots <- struct{}{}
	}
	input := buf.NewSize(32)
	if _, err := input.WriteString("over capacity"); err != nil {
		t.Fatal(err)
	}
	initialized := false
	handler.NewPacket(context.Background(), netip.AddrPort{}, input, M.Metadata{Destination: M.SocksaddrFromNetIP(destination)}, func(N.PacketConn) N.PacketWriter { initialized = true; return nil })
	if initialized || input.Len() != 0 {
		t.Fatal("over-capacity DNS retained an input or created a writer")
	}
	if err := runtime.Stop(); err != nil {
		t.Fatal(err)
	}
}

func TestPacketSessionDropsNewUDPWhenGoroutineBudgetExceeded(t *testing.T) {
	runtime, err := StartRuntime(staticConfiguration(), t.TempDir(), "")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { runtime.Stop() })
	var drops atomic.Int64
	handler := &packetSessionStackHandler{
		session:         runtime.packetSession,
		dnsSlots:        make(chan struct{}, 32),
		lowMemory:       true,
		maxGoroutines:   1,
		udpDrops:        &drops,
		ListenerHandler: &sing_tun.ListenerHandler{DnsAddrPorts: []netip.AddrPort{netip.MustParseAddrPort("198.18.0.2:53")}},
	}
	input := buf.NewSize(32)
	if _, err := input.WriteString("udp payload"); err != nil {
		t.Fatal(err)
	}
	initialized := false
	destination := netip.MustParseAddrPort("198.18.0.99:443")
	handler.NewPacket(context.Background(), netip.MustParseAddrPort("198.18.0.1:12345"), input, M.Metadata{Destination: M.SocksaddrFromNetIP(destination)}, func(N.PacketConn) N.PacketWriter { initialized = true; return nil })
	if initialized || input.Len() != 0 {
		t.Fatal("goroutine-limited UDP retained an input or created a writer")
	}
	if drops.Load() != 1 {
		t.Fatalf("expected udpDrops=1, got %d", drops.Load())
	}
	if err := runtime.Stop(); err != nil {
		t.Fatal(err)
	}
}

func TestAutomaticHealthCheckIsCancelledBeforeRestart(t *testing.T) {
	sockets := newModernProtocolFixture(t, "hysteria2")
	source := []byte(fmt.Sprintf("mode: rule\nproxy-providers:\n  local:\n    type: inline\n    payload: [{name: Local-Direct, type: direct}]\n    health-check: {enable: true, url: 'http://%s/synthetic-health', interval: 1, lazy: false}\nproxy-groups:\n  - {name: Choice, type: select, use: [local]}\nrules: ['MATCH,Choice']\n", sockets.address))
	runtime, err := StartRuntime(source, t.TempDir(), "")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { runtime.Stop() })
	listener := sockets.sockets.tcp.(*net.TCPListener)
	if err := listener.SetDeadline(time.Now().Add(3 * time.Second)); err != nil {
		t.Fatal(err)
	}
	peer, err := listener.Accept()
	if err != nil {
		t.Fatal("automatic health check did not reach the controlled listener")
	}
	defer peer.Close()
	if err := peer.SetReadDeadline(time.Now().Add(time.Second)); err != nil {
		t.Fatal(err)
	}
	firstLine, err := bufio.NewReader(peer).ReadString('\n')
	if err != nil || !strings.Contains(firstLine, "/synthetic-health") {
		t.Fatal("expected a pending HTTP health request")
	}
	began := time.Now()
	if err := runtime.Stop(); err != nil {
		t.Fatal(err)
	}
	if time.Since(began) > time.Second {
		t.Fatal("automatic health request did not cancel promptly")
	}
	next, err := StartRuntime(staticConfiguration(), t.TempDir(), "")
	if err != nil {
		t.Fatal(err)
	}
	if err := next.Stop(); err != nil {
		t.Fatal(err)
	}
}
