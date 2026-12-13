package corebridge

import (
	"io"
	"testing"
)

// 只接收真实握手起始字节，不完成握手；用于确认停止能取消拨号阶段。
func (f *encryptedDNSFixture) startHandshakeBlackhole(t *testing.T) {
	t.Helper()
	f.workers.Add(1)
	go func() {
		defer f.workers.Done()
		if f.udp != nil {
			data := make([]byte, 4096)
			count, _, err := f.udp.ReadFrom(data)
			if err != nil {
				return
			}
			if count < 1200 || data[0]&0xc0 != 0xc0 {
				f.invalidWire.Store(true)
			}
			f.notify(f.received)
			return
		}
		conn, err := f.tcp.Accept()
		if err != nil {
			return
		}
		f.track(conn)
		defer conn.Close()
		data := make([]byte, 8192)
		count, err := io.ReadAtLeast(conn, data, 5)
		if err != nil {
			return
		}
		if count < 5 || data[0] != 22 || data[1] != 3 {
			f.invalidWire.Store(true)
		}
		f.notify(f.received)
		_, _ = io.Copy(io.Discard, conn)
		f.notify(f.cancelled)
	}()
}
