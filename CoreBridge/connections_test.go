package corebridge

import (
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"net/netip"
	"strings"
	"testing"
	"time"

	"github.com/gofrs/uuid/v5"
	A "github.com/metacubex/mihomo/common/atomic"
	"github.com/metacubex/mihomo/component/resolver"
	C "github.com/metacubex/mihomo/constant"
	"github.com/metacubex/mihomo/tunnel/statistic"
)

type fixtureTracker struct {
	C.Conn
	info *statistic.TrackerInfo
}

func (f *fixtureTracker) ID() string                   { return f.info.UUID.String() }
func (f *fixtureTracker) Info() *statistic.TrackerInfo { return f.info }
func (f *fixtureTracker) Close() error                 { statistic.DefaultManager.Leave(f); return nil }

func TestLiveConnectionReadAndCloseThroughPacketStack(t *testing.T) {
	listener, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer listener.Close()
	go func() {
		for {
			conn, err := listener.Accept()
			if err != nil {
				return
			}
			go func() { defer conn.Close(); io.Copy(conn, conn) }()
		}
	}()
	runtime, err := StartRuntime(controlConfiguration("http://127.0.0.1:9"), t.TempDir(), "")
	if err != nil {
		t.Fatal(err)
	}
	defer runtime.Stop()
	client := connectedClient(t, runtime)
	synthetic := netip.MustParseAddr("192.0.2.64")
	resolver.InsertHostByIP(synthetic, "echo.velune.test")
	destination := netip.AddrPortFrom(synthetic, netip.MustParseAddrPort(listener.Addr().String()).Port())
	ctx, cancel := context.WithTimeout(context.Background(), time.Second)
	defer cancel()
	conn, err := client.DialTCP(ctx, "tcp4", netip.AddrPort{}, destination)
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()
	conn.SetDeadline(time.Now().Add(3 * time.Second))
	if _, err = conn.Write([]byte("retained-live-traffic")); err != nil {
		t.Fatal(err)
	}
	if _, err = io.ReadFull(conn, make([]byte, 21)); err != nil {
		t.Fatal(err)
	}
	var found ConnectionSummary
	for deadline := time.Now().Add(time.Second); time.Now().Before(deadline); {
		reply := runtime.Command(ControlRequest{Command: "connections", Query: "echo.velune.test"})
		if reply.Connections == nil {
			t.Fatal(reply)
		}
		if len(reply.Connections.Items) > 0 {
			found = reply.Connections.Items[0]
			break
		}
		time.Sleep(time.Millisecond)
	}
	if !validConnectionID(found.ID) || found.Network != "tcp" || found.Rule != "Match" || found.Upload < 21 || found.Download < 21 || len(found.Chains) == 0 {
		t.Fatal("missing actual flow fields", found)
	}
	reply := runtime.Command(ControlRequest{Command: "closeConnection", ConnectionID: found.ID})
	if reply.ClosedConnectionID != found.ID {
		t.Fatal(reply)
	}
	if reply = runtime.Command(ControlRequest{Command: "closeConnection", ConnectionID: found.ID}); reply.Error != "notFound" {
		t.Fatal("closed tracker retained", reply)
	}
	conn.SetReadDeadline(time.Now().Add(time.Second))
	if _, err = conn.Read(make([]byte, 1)); err == nil {
		t.Fatal("closed flow still readable")
	}
	runtime.Stop()
	if reply = runtime.Command(ControlRequest{Command: "closeConnection", ConnectionID: found.ID}); reply.Error != "notRunning" {
		t.Fatal(reply)
	}
}

func TestConnectionCursorBudgetPrivacyAndSessionTotals(t *testing.T) {
	runtime, err := StartRuntime(staticConfiguration(), t.TempDir(), "")
	if err != nil {
		t.Fatal(err)
	}
	defer runtime.Stop()
	for index := 0; index < 70; index++ {
		id, _ := uuid.FromString(fmt.Sprintf("%08x-0000-4000-8000-000000000001", index+1))
		info := &statistic.TrackerInfo{UUID: id, Start: time.Now(), Metadata: &C.Metadata{NetWork: C.TCP, Host: "safe.velune.test", DstPort: 443, InUser: "credential-secret", ProcessPath: "private-process-path"},
			Rule: "DomainSuffix", RulePayload: strings.Repeat("机", 300), Chain: C.Chain{"Leaf", strings.Repeat("group", 100), "break\nline"}, UploadTotal: A.NewInt64(3), DownloadTotal: A.NewInt64(7)}
		statistic.DefaultManager.Join(&fixtureTracker{info: info})
	}
	statistic.DefaultManager.PushUploaded(23)
	statistic.DefaultManager.PushDownloaded(29)
	cursor := ""
	seen := map[string]bool{}
	for {
		reply := runtime.Command(ControlRequest{Command: "connections", Query: "safe.velune", ConnectionCursor: cursor, Limit: 32})
		page := reply.Connections
		if page == nil || page.Total != 70 || page.ActiveTotal != 70 || page.Upload != 23 || page.Download != 29 {
			t.Fatal(reply)
		}
		encoded, _ := json.Marshal(reply)
		if len(encoded) > MaxControlSize || strings.Contains(string(encoded), "credential-secret") || strings.Contains(string(encoded), "private-process-path") {
			t.Fatal("unbounded or private output")
		}
		for _, item := range page.Items {
			if seen[item.ID] || item.ID <= cursor || !item.Truncated || len(item.RulePayload) > 256 {
				t.Fatal("invalid cursor or bounds")
			}
			seen[item.ID] = true
		}
		if page.NextCursor == "" {
			break
		}
		cursor = page.NextCursor
	}
	if len(seen) != 70 {
		t.Fatal("lost paged connections", len(seen))
	}
	if reply := runtime.Command(ControlRequest{Command: "connections", ConnectionCursor: "bad"}); reply.Error != "invalidRequest" {
		t.Fatal(reply)
	}
	if reply := runtime.Command(ControlRequest{Command: "closeConnection", ConnectionID: "bad"}); reply.Error != "invalidRequest" {
		t.Fatal(reply)
	}
	runtime.Stop()
	next, err := StartRuntime(staticConfiguration(), t.TempDir(), "")
	if err != nil {
		t.Fatal(err)
	}
	defer next.Stop()
	reply := next.Command(ControlRequest{Command: "connections"})
	if reply.Connections == nil || reply.Connections.Upload != 0 || reply.Connections.Download != 0 || reply.Connections.ActiveTotal != 0 {
		t.Fatal("previous session leaked", reply)
	}
}

func TestUDPConnectionReadAndClose(t *testing.T) {
	socket, err := net.ListenPacket("udp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer socket.Close()
	go func() {
		buffer := make([]byte, 1500)
		for {
			n, peer, err := socket.ReadFrom(buffer)
			if err != nil {
				return
			}
			socket.WriteTo(buffer[:n], peer)
		}
	}()
	runtime, err := StartRuntime(controlConfiguration("http://127.0.0.1:9"), t.TempDir(), "")
	if err != nil {
		t.Fatal(err)
	}
	defer runtime.Stop()
	client := connectedClient(t, runtime)
	synthetic := netip.MustParseAddr("192.0.2.65")
	resolver.InsertHostByIP(synthetic, "echo.velune.test")
	destination := netip.AddrPortFrom(synthetic, netip.MustParseAddrPort(socket.LocalAddr().String()).Port())
	conn, err := client.DialUDP(context.Background(), "udp4", netip.AddrPort{}, destination)
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()
	conn.SetDeadline(time.Now().Add(3 * time.Second))
	if _, err = conn.Write([]byte("udp-live")); err != nil {
		t.Fatal(err)
	}
	if _, err = conn.Read(make([]byte, 100)); err != nil {
		t.Fatal(err)
	}
	reply := runtime.Command(ControlRequest{Command: "connections", Query: "echo.velune.test"})
	if reply.Connections == nil || len(reply.Connections.Items) != 1 {
		t.Fatal(reply)
	}
	value := reply.Connections.Items[0]
	if value.Network != "udp" || value.Upload < 8 || value.Download < 8 {
		t.Fatal(value)
	}
	if closed := runtime.Command(ControlRequest{Command: "closeConnection", ConnectionID: value.ID}); closed.ClosedConnectionID != value.ID {
		t.Fatal(closed)
	}
	reply = runtime.Command(ControlRequest{Command: "connections", Query: "echo.velune.test"})
	if reply.Connections == nil || len(reply.Connections.Items) != 0 {
		t.Fatal("UDP tracker retained", reply)
	}
}
