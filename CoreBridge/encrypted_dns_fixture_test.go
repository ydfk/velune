package corebridge

import (
	"bytes"
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/base64"
	"encoding/binary"
	"encoding/pem"
	"io"
	"math/big"
	"net"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	H "github.com/metacubex/http"
	"github.com/metacubex/quic-go/http3"
	TLS "github.com/metacubex/tls"
	D "github.com/miekg/dns"
	"go.yaml.in/yaml/v3"
)

const encryptedDNSHost = "resolver.velune.test"

type encryptedDNSFixture struct {
	bootstrap               net.PacketConn
	variant                 string
	certificate, privateKey string
	address                 string
	tcp                     net.Listener
	udp                     net.PacketConn
	context                 context.Context
	cancel                  context.CancelFunc
	workers                 sync.WaitGroup
	mutex                   sync.Mutex
	connections             map[io.Closer]struct{}
	requests                atomic.Int64
	invalidWire             atomic.Bool
	received                chan struct{}
	cancelled               chan struct{}
	hold                    bool
}

func newEncryptedDNSFixture(t *testing.T, variant string, hold, validName bool) *encryptedDNSFixture {
	t.Helper()
	ctx, cancel := context.WithCancel(context.Background())
	certificate, key := encryptedDNSCertificate(t, validName)
	f := &encryptedDNSFixture{variant: variant, certificate: certificate, privateKey: key, context: ctx, cancel: cancel,
		connections: map[io.Closer]struct{}{}, received: make(chan struct{}, 32), cancelled: make(chan struct{}, 32), hold: hold}
	var err error
	if variant == "doq" || variant == "doh-h3" {
		f.udp, err = net.ListenPacket("udp4", "127.0.0.1:0")
		if err == nil {
			f.address = f.udp.LocalAddr().String()
		}
	} else {
		f.tcp, err = net.Listen("tcp4", "127.0.0.1:0")
		if err == nil {
			f.address = f.tcp.Addr().String()
		}
	}
	if err != nil {
		t.Fatal(err)
	}
	f.bootstrap, err = net.ListenPacket("udp4", "127.0.0.1:0")
	if err != nil {
		if f.tcp != nil {
			f.tcp.Close()
		}
		if f.udp != nil {
			f.udp.Close()
		}
		t.Fatal(err)
	}
	t.Cleanup(func() {
		f.cancel()
		f.bootstrap.Close()
		if f.tcp != nil {
			f.tcp.Close()
		}
		if f.udp != nil {
			f.udp.Close()
		}
		f.mutex.Lock()
		for conn := range f.connections {
			conn.Close()
		}
		f.mutex.Unlock()
		f.workers.Wait()
	})
	return f
}
func encryptedDNSCertificate(t *testing.T, validName bool) (string, string) {
	t.Helper()
	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	name := encryptedDNSHost
	if !validName {
		name = "wrong-resolver.velune.test"
	}
	template := &x509.Certificate{SerialNumber: big.NewInt(1), Subject: pkix.Name{CommonName: name}, DNSNames: []string{name},
		NotBefore: time.Now().Add(-time.Hour), NotAfter: time.Now().Add(time.Hour),
		KeyUsage: x509.KeyUsageDigitalSignature | x509.KeyUsageCertSign, ExtKeyUsage: []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth}, IsCA: true, BasicConstraintsValid: true}
	certificate, err := x509.CreateCertificate(rand.Reader, template, template, &key.PublicKey, key)
	if err != nil {
		t.Fatal(err)
	}
	privateKey, err := x509.MarshalPKCS8PrivateKey(key)
	if err != nil {
		t.Fatal(err)
	}
	return string(pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: certificate})), string(pem.EncodeToMemory(&pem.Block{Type: "PRIVATE KEY", Bytes: privateKey}))
}
func (f *encryptedDNSFixture) notify(channel chan struct{}) {
	select {
	case channel <- struct{}{}:
	default:
	}
}
func (f *encryptedDNSFixture) track(conn io.Closer) {
	f.mutex.Lock()
	defer f.mutex.Unlock()
	if f.context.Err() != nil {
		_ = conn.Close()
		return
	}
	f.connections[conn] = struct{}{}
}
func (f *encryptedDNSFixture) tlsConfig(t *testing.T, protocols []string) *TLS.Config {
	t.Helper()
	pair, err := TLS.X509KeyPair([]byte(f.certificate), []byte(f.privateKey))
	if err != nil {
		t.Fatal(err)
	}
	return &TLS.Config{Certificates: []TLS.Certificate{pair}, MinVersion: TLS.VersionTLS12, NextProtos: protocols}
}
func (f *encryptedDNSFixture) source(t *testing.T, trusted bool) []byte {
	t.Helper()
	_, port, err := net.SplitHostPort(f.address)
	if err != nil {
		t.Fatal(err)
	}
	endpoint := net.JoinHostPort(encryptedDNSHost, port)
	switch f.variant {
	case "dot":
		endpoint = "tls://" + endpoint
	case "doq":
		endpoint = "quic://" + endpoint
	default:
		endpoint = "https://" + endpoint + "/dns-query"
		if f.variant == "doh-h3" {
			endpoint += "#h3=true"
		}
	}
	root := f.certificate
	if !trusted {
		root, _ = encryptedDNSCertificate(t, true)
	}
	source, err := yaml.Marshal(map[string]any{"mode": "rule", "ipv6": true, "hosts": map[string]string{encryptedDNSHost: "127.0.0.1"},
		"tls": map[string]any{"custom-certifactes": []string{root}}, "dns": map[string]any{"enable": true, "enhanced-mode": "redir-host", "ipv6": true, "default-nameserver": []string{"udp://" + f.bootstrap.LocalAddr().String()}, "nameserver": []string{endpoint}},
		"rules": []string{"MATCH,DIRECT"}})
	if err != nil {
		t.Fatal("could not encode synthetic encrypted DNS source")
	}
	return source
}
func (f *encryptedDNSFixture) answer(query *D.Msg) []byte {
	response := new(D.Msg)
	response.SetReply(query)
	if len(query.Question) != 1 {
		f.invalidWire.Store(true)
		response.Rcode = D.RcodeFormatError
	} else {
		question := query.Question[0]
		header := D.RR_Header{Name: question.Name, Rrtype: question.Qtype, Class: D.ClassINET, Ttl: 30}
		if question.Qtype == D.TypeAAAA {
			response.Answer = []D.RR{&D.AAAA{Hdr: header, AAAA: net.ParseIP("2001:db8::77")}}
		} else {
			response.Answer = []D.RR{&D.A{Hdr: header, A: net.ParseIP("203.0.113.77")}}
		}
	}
	output, err := response.Pack()
	if err != nil {
		f.invalidWire.Store(true)
	}
	return output
}
func (f *encryptedDNSFixture) readMessage(reader io.Reader) (*D.Msg, error) {
	var size [2]byte
	if _, err := io.ReadFull(reader, size[:]); err != nil {
		return nil, err
	}
	payload := make([]byte, int(binary.BigEndian.Uint16(size[:])))
	if _, err := io.ReadFull(reader, payload); err != nil {
		return nil, err
	}
	message := new(D.Msg)
	if err := message.Unpack(payload); err != nil {
		return nil, err
	}
	return message, nil
}
func writeEncryptedDNSMessage(writer io.Writer, payload []byte) error {
	output := make([]byte, 2+len(payload))
	binary.BigEndian.PutUint16(output, uint16(len(payload)))
	copy(output[2:], payload)
	_, err := io.Copy(writer, bytes.NewReader(output))
	return err
}

func (f *encryptedDNSFixture) start(t *testing.T) {
	t.Helper()
	if f.variant == "doq" {
		f.startQUIC(t)
		return
	}
	if f.variant == "dot" {
		listener := TLS.NewListener(f.tcp, f.tlsConfig(t, nil))
		f.workers.Add(1)
		go func() {
			defer f.workers.Done()
			for {
				conn, err := listener.Accept()
				if err != nil {
					return
				}
				f.track(conn)
				f.workers.Add(1)
				go func() {
					defer f.workers.Done()
					defer conn.Close()
					for {
						message, err := f.readMessage(conn)
						if err != nil {
							return
						}
						f.requests.Add(1)
						f.notify(f.received)
						if f.hold {
							_, _ = io.Copy(io.Discard, conn)
							f.notify(f.cancelled)
							return
						}
						if writeEncryptedDNSMessage(conn, f.answer(message)) != nil {
							return
						}
					}
				}()
			}
		}()
		return
	}
	handler := H.HandlerFunc(func(writer H.ResponseWriter, request *H.Request) {
		expected := 2
		if f.variant == "doh-h3" {
			expected = 3
		}
		if request.ProtoMajor != expected || request.URL.Path != "/dns-query" {
			f.invalidWire.Store(true)
			writer.WriteHeader(505)
			return
		}
		var data []byte
		var err error
		if request.Method == "GET" {
			data, err = base64.RawURLEncoding.DecodeString(request.URL.Query().Get("dns"))
		} else {
			data, err = io.ReadAll(io.LimitReader(request.Body, 65536))
		}
		query := new(D.Msg)
		if err != nil || query.Unpack(data) != nil || query.Id != 0 {
			f.invalidWire.Store(true)
			writer.WriteHeader(400)
			return
		}
		f.requests.Add(1)
		f.notify(f.received)
		if f.hold {
			<-request.Context().Done()
			f.notify(f.cancelled)
			return
		}
		writer.Header().Set("Content-Type", "application/dns-message")
		_, _ = writer.Write(f.answer(query))
	})
	if f.variant == "doh-h3" {
		server := &http3.Server{TLSConfig: f.tlsConfig(t, []string{"h3"}), Handler: handler}
		t.Cleanup(func() { server.Close() })
		f.workers.Add(1)
		go func() { defer f.workers.Done(); _ = server.Serve(f.udp) }()
	} else {
		server := &H.Server{TLSConfig: f.tlsConfig(t, []string{"h2"}), Handler: handler}
		t.Cleanup(func() { server.Close() })
		f.workers.Add(1)
		go func() { defer f.workers.Done(); _ = server.ServeTLS(f.tcp, "", "") }()
	}
}
