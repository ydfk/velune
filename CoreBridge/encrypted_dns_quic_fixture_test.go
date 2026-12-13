package corebridge

import (
	"testing"

	"github.com/metacubex/quic-go"
	TLS "github.com/metacubex/tls"
)

func (f *encryptedDNSFixture) startQUIC(t *testing.T) {
	t.Helper()
	config := f.tlsConfig(t, []string{"doq"})
	config.MinVersion = TLS.VersionTLS13
	listener, err := quic.Listen(f.udp, config, &quic.Config{})
	if err != nil {
		t.Fatal(err)
	}

	f.track(listener)
	f.workers.Add(1)
	go func() {
		defer f.workers.Done()
		for {
			conn, err := listener.Accept(f.context)
			if err != nil {
				return
			}
			f.track(quicDNSCloser{conn})
			f.workers.Add(1)
			go func() {
				defer f.workers.Done()
				defer conn.CloseWithError(0, "")
				for {
					stream, err := conn.AcceptStream(f.context)
					if err != nil {
						return
					}
					f.workers.Add(1)
					go func() {
						defer f.workers.Done()
						query, err := f.readMessage(stream)
						if err != nil {
							return
						}
						if query.Id != 0 {
							f.invalidWire.Store(true)
							return
						}
						f.requests.Add(1)
						f.notify(f.received)
						if f.hold {
							<-conn.Context().Done()
							f.notify(f.cancelled)
							return
						}
						_ = writeEncryptedDNSMessage(stream, f.answer(query))
						_ = stream.Close()
					}()
				}
			}()
		}
	}()
}

type quicDNSCloser struct{ conn *quic.Conn }

func (c quicDNSCloser) Close() error { return c.conn.CloseWithError(0, "") }
