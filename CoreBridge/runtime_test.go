package corebridge

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"io"
	"net"
	"net/netip"
	goruntime "runtime"
	"strings"
	"testing"
	"time"

	"github.com/metacubex/mihomo/component/resolver"
	"github.com/metacubex/mipstack"
	"github.com/miekg/dns"
)

func staticConfiguration() []byte {
	return []byte("mode: rule\nlog-level: silent\nipv6: true\nrules:\n  - MATCH,DIRECT\n")
}

func connectedClient(t *testing.T, runtime *Runtime) *mipstack.Stack {
	t.Helper()
	client, err := mipstack.New(mipstack.Config{
		LocalAddresses: []netip.Prefix{netip.MustParsePrefix("198.18.0.10/16"), netip.MustParsePrefix("fdfe:dcba:9877::10/64")},
		MTU:            MaxPacketSize,
	})
	if err != nil {
		t.Fatal(err)
	}
	if err = client.Start(); err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithCancel(context.Background())
	t.Cleanup(func() { cancel(); client.Close(); runtime.Stop() })
	go func() {
		buffer := [][]byte{make([]byte, MaxPacketSize)}
		sizes := make([]int, 1)
		for {
			n, err := client.Read(buffer, sizes, 0)
			if err != nil {
				return
			}
			for i := 0; i < n; i++ {
				if runtime.PushPacket(buffer[i][:sizes[i]]) != nil {
					return
				}
			}
		}
	}()
	go func() {
		for {
			packet, err := runtime.PullPacket(ctx)
			if err != nil {
				return
			}
			if _, err = client.Write([][]byte{packet}, 0); err != nil {
				return
			}
		}
	}()
	return client
}

func TestRuntimeTraffic(t *testing.T) {
	for _, family := range []struct{ network, address string }{{"4", "127.0.0.1"}, {"6", "::1"}} {
		t.Run("IPv"+family.network, func(t *testing.T) {
			tcp, err := net.Listen("tcp"+family.network, net.JoinHostPort(family.address, "0"))
			if err != nil {
				t.Fatal(err)
			}
			t.Cleanup(func() { tcp.Close() })
			go func() {
				for {
					conn, err := tcp.Accept()
					if err != nil {
						return
					}
					go func() { defer conn.Close(); io.Copy(conn, conn) }()
				}
			}()
			udp, err := net.ListenPacket("udp"+family.network, net.JoinHostPort(family.address, "0"))
			if err != nil {
				t.Fatal(err)
			}
			t.Cleanup(func() { udp.Close() })
			go func() {
				buffer := make([]byte, 2048)
				for {
					n, peer, err := udp.ReadFrom(buffer)
					if err != nil {
						return
					}
					udp.WriteTo(buffer[:n], peer)
				}
			}()

			configuration := append(staticConfiguration(), []byte(fmt.Sprintf("hosts:\n  echo.velune.test: %s\ndns:\n  enable: true\n  enhanced-mode: redir-host\n  nameserver: [127.0.0.1]\n", family.address))...)
			runtime, err := StartRuntime(configuration, t.TempDir(), "")
			if err != nil {
				t.Fatal(err)
			}
			client := connectedClient(t, runtime)
			synthetic := netip.MustParseAddr("192.0.2.20")
			if family.network == "6" {
				synthetic = netip.MustParseAddr("2001:db8::20")
			}
			resolver.InsertHostByIP(synthetic, "echo.velune.test")
			for _, transport := range []string{"tcp", "udp"} {
				t.Run(transport, func(t *testing.T) {
					ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
					defer cancel()
					target := tcp.Addr().String()
					if transport == "udp" {
						target = udp.LocalAddr().String()
					}
					destination := netip.MustParseAddrPort(target)
					destination = netip.AddrPortFrom(synthetic, destination.Port())
					var conn net.Conn
					if transport == "tcp" {
						conn, err = client.DialTCP(ctx, "tcp"+family.network, netip.AddrPort{}, destination)
					} else {
						conn, err = client.DialUDP(ctx, "udp"+family.network, netip.AddrPort{}, destination)
					}
					if err != nil {
						t.Fatal(err)
					}
					defer conn.Close()
					conn.SetDeadline(time.Now().Add(5 * time.Second))
					message := []byte("velune packetFlow round-trip " + transport + family.network)
					if _, err = conn.Write(message); err != nil {
						t.Fatal(err)
					}
					output := make([]byte, len(message))
					if _, err = io.ReadFull(conn, output); err != nil {
						t.Fatal(err)
					}
					if !bytes.Equal(message, output) {
						t.Fatal("payload mismatch")
					}
				})
			}
		})
	}
}

func TestRuntimeDNS(t *testing.T) {
	socket, err := net.ListenPacket("udp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	server := &dns.Server{PacketConn: socket, Handler: dns.HandlerFunc(func(w dns.ResponseWriter, request *dns.Msg) {
		response := new(dns.Msg)
		response.SetReply(request)
		response.Answer = []dns.RR{&dns.A{Hdr: dns.RR_Header{Name: request.Question[0].Name, Rrtype: dns.TypeA, Class: dns.ClassINET, Ttl: 30}, A: net.ParseIP("203.0.113.9")}}
		w.WriteMsg(response)
	})}
	go server.ActivateAndServe()
	t.Cleanup(func() { server.Shutdown() })
	content := append(staticConfiguration(), []byte(fmt.Sprintf("dns:\n  enable: true\n  enhanced-mode: redir-host\n  default-nameserver: [127.0.0.1]\n  nameserver: ['udp://%s']\n", socket.LocalAddr()))...)
	runtime, err := StartRuntime(content, t.TempDir(), "")
	if err != nil {
		t.Fatal(err)
	}
	client := connectedClient(t, runtime)
	conn, err := client.DialUDP(context.Background(), "udp4", netip.AddrPort{}, netip.MustParseAddrPort("198.18.0.2:53"))
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()
	conn.SetDeadline(time.Now().Add(5 * time.Second))
	query := new(dns.Msg)
	query.SetQuestion("probe.velune.test.", dns.TypeA)
	wire, _ := query.Pack()
	if _, err = conn.Write(wire); err != nil {
		t.Fatal(err)
	}
	buffer := make([]byte, 1500)
	n, err := conn.Read(buffer)
	if err != nil {
		t.Fatal(err)
	}
	var response dns.Msg
	if err = response.Unpack(buffer[:n]); err != nil {
		t.Fatal(err)
	}
	if len(response.Answer) != 1 || response.Answer[0].(*dns.A).A.String() != "203.0.113.9" {
		t.Fatal("DNS response mismatch")
	}
}

func TestConfigurationBoundaries(t *testing.T) {
	directory := t.TempDir()
	cases := []string{
		"", "[]", "rules: [MATCH,DIRECT]\n---\nrules: []", "rules: [MATCH,missing]",
		"proxy-providers:\n  remote:\n    type: http\n    url: https://example.invalid/secret-token\n",
		"listeners:\n - name: public\n   type: socks\n   port: 7890\n",
		"hosts: &loop\n  self: *loop\n",
	}
	for _, content := range cases {
		if _, err := ValidateConfiguration([]byte(content), directory); err == nil {
			t.Fatalf("invalid configuration accepted")
		} else if strings.Contains(err.Error(), "secret-token") {
			t.Fatal("secret leaked through error")
		}
	}
	content := append(staticConfiguration(), []byte("mixed-port: 7890\nexternal-controller: 0.0.0.0:9090\n")...)
	changes, err := ValidateConfiguration(content, directory)
	if err != nil || len(changes) < 3 {
		t.Fatalf("adaptations missing: %v", err)
	}
	if _, err = ValidateConfiguration(bytes.Repeat([]byte(" "), MaxConfigurationSize+1), directory); !errors.Is(err, ErrConfigurationLimit) {
		t.Fatal(err)
	}
}

func TestRuntimeExclusivityAndRestart(t *testing.T) {
	runtime, err := StartRuntime(staticConfiguration(), t.TempDir(), "")
	if err != nil {
		t.Fatal(err)
	}
	defer runtime.Stop()
	if _, err = StartRuntime(staticConfiguration(), t.TempDir(), ""); !errors.Is(err, ErrAlreadyRunning) {
		t.Fatal(err)
	}
	runtime.Stop()
	runtime.Stop()
	ctx, cancel := context.WithTimeout(context.Background(), time.Second)
	defer cancel()
	if _, err = runtime.PullPacket(ctx); err == nil {
		t.Fatal("closed output remained open")
	}
	next, err := StartRuntime(staticConfiguration(), t.TempDir(), "")
	if err != nil {
		t.Fatal(err)
	}
	next.Stop()
}

func TestInvalidParsedConfigurationThenRestart(t *testing.T) {
	content := []byte("proxies:\n - name: valid\n   type: ss\n   server: 127.0.0.1\n   port: 12345\n   cipher: aes-128-gcm\n   password: synthetic\nrules:\n - MATCH,missing\n")
	for range 8 {
		if _, err := ValidateConfiguration(content, t.TempDir()); err == nil {
			t.Fatal("invalid rule accepted")
		}
		goruntime.GC()
		instance, err := StartRuntime(staticConfiguration(), t.TempDir(), "")
		if err != nil {
			t.Fatal(err)
		}
		instance.Stop()
	}
}
