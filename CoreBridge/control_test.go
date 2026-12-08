package corebridge

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"net/netip"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/metacubex/mihomo/component/resolver"
)

func controlConfiguration(testURL string) []byte {
	return []byte(fmt.Sprintf("mode: rule\nproxies:\n  - {name: A, type: direct}\n  - {name: B, type: direct}\nproxy-groups:\n  - name: Choice\n    type: select\n    proxies: [A, B, REJECT]\n    url: %s\n  - name: Automatic\n    type: url-test\n    proxies: [A, B]\n    url: %s\n    interval: 36000\n    lazy: true\nrules: [\"MATCH,Choice\"]\nhosts:\n  echo.velune.test: 127.0.0.1\ndns:\n  enable: true\n  enhanced-mode: redir-host\n  nameserver: [127.0.0.1]\n", testURL, testURL))
}

func TestControlPagesSelectionModeAndTraffic(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) { w.WriteHeader(204) }))
	defer server.Close()
	runtime, err := StartRuntime(controlConfiguration(server.URL), t.TempDir(), "")
	if err != nil {
		t.Fatal(err)
	}
	defer runtime.Stop()
	all := []GroupSummary{}
	offset := 0
	for {
		reply := runtime.Command(ControlRequest{Command: "groups", Offset: offset, Limit: 1})
		if reply.Error != "" || reply.Groups == nil || len(reply.Groups.Items) != 1 {
			t.Fatal("invalid group page", reply)
		}
		all = append(all, reply.Groups.Items...)
		if reply.Groups.NextOffset == nil {
			break
		}
		offset = *reply.Groups.NextOffset
	}
	if len(all) != 3 || all[0].Name != "Automatic" || all[0].Selectable || !all[1].Selectable {
		t.Fatal("group capabilities mismatch", all)
	}
	members := runtime.Command(ControlRequest{Command: "members", Group: "Choice", Query: "b"})
	if members.Members == nil || len(members.Members.Items) != 1 || members.Members.Items[0].Name != "B" {
		t.Fatal("member search failed", members)
	}
	if reply := runtime.Command(ControlRequest{Command: "select", Group: "Automatic", Node: "B"}); reply.Error != "notSelectable" {
		t.Fatal("automatic group offered manual selection")
	}
	if reply := runtime.Command(ControlRequest{Command: "select", Group: "Choice", Node: "missing"}); reply.Error != "notFound" {
		t.Fatal("missing member accepted")
	}
	for _, mode := range []string{"direct", "global", "rule"} {
		if reply := runtime.Command(ControlRequest{Command: "setMode", Mode: mode}); reply.Mode != mode {
			t.Fatal("mode change failed", reply)
		}
		if reply := runtime.Command(ControlRequest{Command: "mode"}); reply.Mode != mode {
			t.Fatal("mode read failed", reply)
		}
	}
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
	client := connectedClient(t, runtime)
	synthetic := netip.MustParseAddr("192.0.2.40")
	resolver.InsertHostByIP(synthetic, "echo.velune.test")
	destination := netip.AddrPortFrom(synthetic, netip.MustParseAddrPort(listener.Addr().String()).Port())
	for _, node := range []string{"A", "REJECT", "B"} {
		reply := runtime.Command(ControlRequest{Command: "select", Group: "Choice", Node: node})
		if reply.Selection == nil || reply.Selection.Selected != node {
			t.Fatal("selection readback failed", reply)
		}
		ctx, cancel := context.WithTimeout(context.Background(), time.Second)
		conn, err := client.DialTCP(ctx, "tcp4", netip.AddrPort{}, destination)
		cancel()
		if err != nil {
			t.Fatal(err)
		}
		conn.SetDeadline(time.Now().Add(time.Second))
		_, writeErr := conn.Write([]byte("control-route"))
		output := make([]byte, len("control-route"))
		_, readErr := io.ReadFull(conn, output)
		conn.Close()
		if node == "REJECT" {
			if writeErr == nil && readErr == nil {
				t.Fatal("REJECT selection still carried traffic")
			}
		} else if writeErr != nil || readErr != nil || !bytes.Equal(output, []byte("control-route")) {
			t.Fatal("selected route failed", writeErr, readErr)
		}
	}
}

func TestControlDelayStatusTimeoutAndPrivacy(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/slow":
			<-r.Context().Done()
		case "/error":
			w.WriteHeader(503)
		default:
			w.WriteHeader(204)
		}
	}))
	defer server.Close()
	runtime, err := StartRuntime(controlConfiguration(server.URL), t.TempDir(), "")
	if err != nil {
		t.Fatal(err)
	}
	defer runtime.Stop()
	reply := runtime.Command(ControlRequest{Command: "delay", Group: "Choice", Node: "A", URL: server.URL, TimeoutMS: 1000})
	if reply.Measurement == nil || reply.Measurement.DurationMS == 0 {
		t.Fatal("actual HEAD test failed", reply)
	}
	if reply := runtime.Command(ControlRequest{Command: "delay", Group: "Choice", Node: "A", URL: server.URL + "/error"}); reply.Error != "testFailed" {
		t.Fatal("unexpected HTTP status accepted", reply)
	}
	if reply := runtime.Command(ControlRequest{Command: "delay", Group: "Choice", Node: "A", URL: server.URL + "/slow", TimeoutMS: 100}); reply.Error != "timeout" {
		t.Fatal("deadline not enforced", reply)
	}
	reply = runtime.Command(ControlRequest{Command: "delay", Group: "Choice", Node: "A", URL: "https://synthetic-user:synthetic-password@example.invalid"})
	encoded, _ := json.Marshal(reply)
	if reply.Error != "invalidRequest" || strings.Contains(string(encoded), "synthetic-password") {
		t.Fatal("credential URL leaked or accepted")
	}
	runtime.Stop()
	if reply := runtime.Command(ControlRequest{Command: "groups"}); reply.Error != "notRunning" {
		t.Fatal("stopped runtime remained controllable")
	}
}

func TestControlDelayConcurrencyAndStopCancellation(t *testing.T) {
	entered := make(chan struct{}, 4)
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/blocked" {
			entered <- struct{}{}
			<-r.Context().Done()
			return
		}
		w.WriteHeader(204)
	}))
	defer server.Close()
	runtime, err := StartRuntime(controlConfiguration(server.URL), t.TempDir(), "")
	if err != nil {
		t.Fatal(err)
	}
	defer runtime.Stop()
	replies := make(chan ControlReply, 4)
	var group sync.WaitGroup
	for index := 0; index < 4; index++ {
		group.Add(1)
		go func() {
			defer group.Done()
			replies <- runtime.Command(ControlRequest{Command: "delay", Group: "Choice", Node: "A", URL: server.URL + "/blocked", TimeoutMS: 5000})
		}()
	}
	for index := 0; index < 4; index++ {
		select {
		case <-entered:
		case <-time.After(3 * time.Second):
			t.Fatal("measurement did not begin")
		}
	}
	if reply := runtime.Command(ControlRequest{Command: "delay", Group: "Choice", Node: "B", URL: server.URL}); reply.Error != "busy" {
		t.Fatal("concurrency budget exceeded", reply)
	}
	stopped := make(chan struct{})
	go func() { runtime.Stop(); close(stopped) }()
	select {
	case <-stopped:
	case <-time.After(2 * time.Second):
		t.Fatal("stop did not cancel in-flight measurements")
	}
	group.Wait()
	close(replies)
	for reply := range replies {
		if reply.Error != "notRunning" {
			t.Fatal("cancelled measurement reported success", reply)
		}
	}
}

func TestControlModesChangeRouting(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) { w.WriteHeader(204) }))
	defer server.Close()
	runtime, err := StartRuntime(controlConfiguration(server.URL), t.TempDir(), "")
	if err != nil {
		t.Fatal(err)
	}
	defer runtime.Stop()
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
	client := connectedClient(t, runtime)
	synthetic := netip.MustParseAddr("192.0.2.41")
	resolver.InsertHostByIP(synthetic, "echo.velune.test")
	destination := netip.AddrPortFrom(synthetic, netip.MustParseAddrPort(listener.Addr().String()).Port())
	for _, scenario := range []struct {
		mode, choice, global string
		pass                 bool
	}{
		{"rule", "REJECT", "A", false},
		{"global", "REJECT", "A", true},
		{"direct", "REJECT", "Choice", true},
		{"rule", "A", "Choice", true},
	} {
		for _, selection := range []struct{ group, node string }{{"Choice", scenario.choice}, {"GLOBAL", scenario.global}} {
			if reply := runtime.Command(ControlRequest{Command: "select", Group: selection.group, Node: selection.node}); reply.Error != "" {
				t.Fatal("test selection unavailable", reply)
			}
		}
		runtime.Command(ControlRequest{Command: "setMode", Mode: scenario.mode})
		ctx, cancel := context.WithTimeout(context.Background(), time.Second)
		conn, err := client.DialTCP(ctx, "tcp4", netip.AddrPort{}, destination)
		cancel()
		passed := false
		if err == nil {
			conn.SetDeadline(time.Now().Add(time.Second))
			_, writeErr := conn.Write([]byte("mode"))
			output := make([]byte, 4)
			_, readErr := io.ReadFull(conn, output)
			conn.Close()
			passed = writeErr == nil && readErr == nil && string(output) == "mode"
		}
		if passed != scenario.pass {
			t.Fatalf("mode %s routed incorrectly", scenario.mode)
		}
	}
}
