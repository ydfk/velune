package corebridge

import (
	"context"
	"crypto/x509"
	"encoding/binary"
	"errors"
	"fmt"
	"io"
	"net"
	"net/netip"
	"testing"
	"time"

	"github.com/metacubex/mihomo/component/resolver"
	"github.com/metacubex/mipstack"
	D "github.com/miekg/dns"
)

func encryptedDNSQuery(t *testing.T, client *mipstack.Stack, transport, name string, qtype uint16) *D.Msg {
	t.Helper()
	ctx, cancel := context.WithTimeout(t.Context(), 3*time.Second)
	defer cancel()
	target := netip.MustParseAddrPort("198.18.0.2:53")
	var conn net.Conn
	var err error
	if transport == "tcp" {
		conn, err = client.DialTCP(ctx, "tcp4", netip.AddrPort{}, target)
	} else {
		conn, err = client.DialUDP(ctx, "udp4", netip.AddrPort{}, target)
	}
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()
	if err := conn.SetDeadline(time.Now().Add(3 * time.Second)); err != nil {
		t.Fatal(err)
	}
	query := new(D.Msg)
	query.SetQuestion(name, qtype)
	data, err := query.Pack()
	if err != nil {
		t.Fatal(err)
	}
	if transport == "tcp" {
		err = writeEncryptedDNSMessage(conn, data)
	} else {
		_, err = conn.Write(data)
	}
	if err != nil {
		t.Fatal(err)
	}
	var response []byte
	if transport == "tcp" {
		var size [2]byte
		if _, err := io.ReadFull(conn, size[:]); err != nil {
			t.Fatal(err)
		}
		response = make([]byte, binary.BigEndian.Uint16(size[:]))
		if _, err := io.ReadFull(conn, response); err != nil {
			t.Fatal(err)
		}
	} else {
		response = make([]byte, 4096)
		n, err := conn.Read(response)
		if err != nil {
			t.Fatal(err)
		}
		response = response[:n]
	}
	message := new(D.Msg)
	if message.Unpack(response) != nil || message.Id != query.Id {
		t.Fatal("invalid DNS response or request identity")
	}
	return message
}
func TestEncryptedDNSAnswersAndCacheOverPacketFlow(t *testing.T) {
	for _, variant := range []string{"dot", "doh-h2", "doh-h3", "doq"} {
		t.Run(variant, func(t *testing.T) {
			fixture := newEncryptedDNSFixture(t, variant, false, true)
			fixture.start(t)
			runtime, err := StartRuntime(fixture.source(t, true), t.TempDir(), "")
			if err != nil {
				t.Fatal(err)
			}
			t.Cleanup(func() { runtime.Stop() })
			client := connectedClient(t, runtime)
			for _, transport := range []string{"udp", "tcp"} {
				for _, qtype := range []uint16{D.TypeA, D.TypeAAAA} {
					t.Run(fmt.Sprintf("%s-%d", transport, qtype), func(t *testing.T) {
						name := fmt.Sprintf("query-%s-%d.velune.test.", transport, qtype)
						for range 2 {
							message := encryptedDNSQuery(t, client, transport, name, qtype)
							if message.Rcode != D.RcodeSuccess || len(message.Answer) != 1 {
								t.Fatal("encrypted DNS did not return the controlled answer")
							}
							if qtype == D.TypeA {
								value, ok := message.Answer[0].(*D.A)
								if !ok || value.A.String() != "203.0.113.77" {
									t.Fatal("A answer mismatch")
								}
							} else {
								value, ok := message.Answer[0].(*D.AAAA)
								if !ok || value.AAAA.String() != "2001:db8::77" {
									t.Fatal("AAAA answer mismatch")
								}
							}
						}
					})
				}
			}
			if fixture.requests.Load() != 4 || fixture.invalidWire.Load() {
				t.Fatal("unexpected upstream count, protocol version or wire format")
			}
		})
	}
}
func TestEncryptedDNSPendingRequestsCloseBeforeRestart(t *testing.T) {
	encryptedDNSStopJourney(t, false)
}
func TestEncryptedDNSPendingHandshakesDrainBeforeRestart(t *testing.T) {
	encryptedDNSStopJourney(t, true)
}
func encryptedDNSStopJourney(t *testing.T, handshake bool) {
	for _, variant := range []string{"dot", "doh-h2", "doh-h3", "doq"} {
		for _, transport := range []string{"udp", "tcp"} {
			t.Run(variant+"/"+transport, func(t *testing.T) {
				fixture := newEncryptedDNSFixture(t, variant, true, true)
				if handshake {
					fixture.startHandshakeBlackhole(t)
				} else {
					fixture.start(t)
				}
				runtime, err := StartRuntime(fixture.source(t, true), t.TempDir(), "")
				if err != nil {
					t.Fatal(err)
				}
				t.Cleanup(func() { runtime.Stop() })
				client := connectedClient(t, runtime)
				destination := netip.MustParseAddrPort("198.18.0.2:53")
				var conn net.Conn
				if transport == "tcp" {
					conn, err = client.DialTCP(t.Context(), "tcp4", netip.AddrPort{}, destination)
				} else {
					conn, err = client.DialUDP(t.Context(), "udp4", netip.AddrPort{}, destination)
				}
				if err != nil {
					t.Fatal(err)
				}
				defer conn.Close()
				query := new(D.Msg)
				query.SetQuestion("pending-encrypted.velune.test.", D.TypeA)
				data, err := query.Pack()
				if err != nil {
					t.Fatal(err)
				}
				if transport == "tcp" {
					err = writeEncryptedDNSMessage(conn, data)
				} else {
					_, err = conn.Write(data)
				}
				if err != nil {
					t.Fatal(err)
				}
				select {
				case <-fixture.received:
				case <-time.After(3 * time.Second):
					t.Fatal("encrypted request/handshake did not reach controlled server")
				}
				if fixture.invalidWire.Load() {
					t.Fatal("unexpected handshake wire format")
				}
				if !handshake || fixture.tcp != nil {
					select {
					case <-fixture.cancelled:
						t.Fatal("upstream ended before the requested stop")
					default:
					}
				}
				began := time.Now()
				if err := runtime.Stop(); err != nil {
					t.Fatal(err)
				}
				if time.Since(began) > time.Second {
					t.Fatal("pending encrypted DNS did not drain promptly")
				}
				if !handshake || fixture.tcp != nil {
					select {
					case <-fixture.cancelled:
					case <-time.After(time.Second):
						t.Fatal("upstream request remained alive after runtime stop")
					}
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
}
func TestEncryptedDNSRejectsUntrustedAndWrongName(t *testing.T) {
	for _, variant := range []string{"dot", "doh-h2", "doh-h3", "doq"} {
		for _, mutation := range []string{"untrusted", "wrong-name"} {
			t.Run(variant+"/"+mutation, func(t *testing.T) {
				fixture := newEncryptedDNSFixture(t, variant, false, mutation != "wrong-name")
				fixture.start(t)
				runtime, err := StartRuntime(fixture.source(t, mutation != "untrusted"), t.TempDir(), "")
				if err != nil {
					t.Fatal(err)
				}
				t.Cleanup(func() { runtime.Stop() })
				query := new(D.Msg)
				query.SetQuestion("rejected-encrypted.velune.test.", D.TypeA)
				ctx, cancel := context.WithTimeout(runtime.packetSession.Context(), 2*time.Second)
				defer cancel()
				_, err = resolver.DefaultResolver.ExchangeContext(ctx, query)
				if mutation == "untrusted" {
					var reason x509.UnknownAuthorityError
					if !errors.As(err, &reason) {
						t.Fatalf("expected explicit untrusted-certificate error, received %T: %v", err, err)
					}
				} else {
					var reason x509.HostnameError
					if !errors.As(err, &reason) {
						t.Fatalf("expected explicit hostname error, received %T: %v", err, err)
					}
				}
				if fixture.requests.Load() != 0 {
					t.Fatal("rejected TLS peer received a DNS query")
				}
			})
		}
	}
}
