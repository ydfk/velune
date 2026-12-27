package corebridge

import (
	"encoding/json"
	"fmt"
	"strings"
	"sync"
	"testing"
	"time"

	L "github.com/metacubex/mihomo/log"
)

func awaitLog(t *testing.T, r *Runtime, kind string) *LogPage {
	t.Helper()
	for deadline := time.Now().Add(2 * time.Second); time.Now().Before(deadline); {
		page := r.Command(ControlRequest{Command: "logs", LogLevel: "debug", Limit: 32}).Logs
		if page != nil {
			for _, entry := range page.Items {
				if entry.Kind == kind {
					return page
				}
			}
		}
		time.Sleep(time.Millisecond)
	}
	t.Fatal("log event not received")
	return nil
}
func TestLogSubscriptionRedactsBeforeStorageAndCapturesRealCore(t *testing.T) {
	r, err := StartRuntime(staticConfiguration(), t.TempDir(), "")
	if err != nil {
		t.Fatal(err)
	}
	defer r.Stop()
	// 通过真实公开订阅通道，包含全部自由字段；返回的结构只允许固定代码。
	L.Warnln("[TCP] dial credential-secret (match token-secret) 10.1.2.3 --> hidden-host.invalid error: connection refused https://u:p@hidden.invalid/?token=secret")
	page := awaitLog(t, r, "tcp")
	data, _ := json.Marshal(page)
	for _, secret := range []string{"credential-secret", "token-secret", "10.1.2.3", "hidden-host", "https://", "u:p", "token="} {
		if strings.Contains(string(data), secret) {
			t.Fatal("raw payload escaped redaction boundary")
		}
	}
	found := false
	for _, entry := range page.Items {
		if entry.Kind == "tcp" && entry.Reason == "refused" && entry.Level == "warning" {
			found = true
		}
	}
	if !found {
		t.Fatal("classification missing")
	}
	// 同一包中的 journal 也不保留自由文本，而不只是 JSON 时再过滤。
	r.logs.mu.Lock()
	stored := r.logs.entries
	r.logs.mu.Unlock()
	for _, entry := range stored {
		encoded, _ := json.Marshal(entry)
		if strings.Contains(string(encoded), "secret") {
			t.Fatal("stored raw data")
		}
	}
}
func TestLogRingPaginationClearAndCaptureLevel(t *testing.T) {
	r, err := StartRuntime(staticConfiguration(), t.TempDir(), "")
	if err != nil {
		t.Fatal(err)
	}
	defer r.Stop()
	r.Command(ControlRequest{Command: "clearLogs"})
	for i := 0; i < MaxLogRecords+44; i++ {
		r.logs.append(L.WARNING, "dns", "timeout")
	}
	before := int64(0)
	seen := map[int64]bool{}
	for {
		page := r.Command(ControlRequest{Command: "logs", LogLevel: "warning", LogBefore: before, Limit: 32}).Logs
		if page == nil || page.Retained != 256 || page.Total != 256 || page.Evicted < 44 {
			t.Fatal("ring budget", page)
		}
		for _, entry := range page.Items {
			if seen[entry.Sequence] || (before > 0 && entry.Sequence >= before) {
				t.Fatal("cursor loop")
			}
			seen[entry.Sequence] = true
		}
		if page.NextBefore == nil {
			break
		}
		before = *page.NextBefore
	}
	if len(seen) != 256 {
		t.Fatal("lost page", len(seen))
	}
	settings := r.Command(ControlRequest{Command: "setLogLevel", LogLevel: "error"}).LogSettings
	if settings == nil || settings.Level != "error" {
		t.Fatal(settings)
	}
	r.Command(ControlRequest{Command: "clearLogs"})
	r.logs.append(L.INFO, "tcp", "none")
	r.logs.append(L.ERROR, "other", "unknown")
	page := r.Command(ControlRequest{Command: "logs"}).Logs
	if len(page.Items) != 1 || page.Items[0].Level != "error" || page.ClearedThrough == 0 {
		t.Fatal(page)
	}
	if r.Command(ControlRequest{Command: "setLogLevel", LogLevel: "silent"}).Error != "invalidRequest" {
		t.Fatal("invalid setting accepted")
	}
	if r.Command(ControlRequest{Command: "logs", LogBefore: -1}).Error != "invalidRequest" {
		t.Fatal("negative cursor accepted")
	}
}
func TestLogBurstStopDrainsSubscriberAndRestartIsolatesStream(t *testing.T) {
	r, err := StartRuntime(staticConfiguration(), t.TempDir(), "")
	if err != nil {
		t.Fatal(err)
	}
	oldStream := r.logs.streamID
	var group sync.WaitGroup
	for i := 0; i < 4; i++ {
		group.Add(1)
		go func(index int) {
			defer group.Done()
			for j := 0; j < 500; j++ {
				L.Warnln("unrecognized secret-%d-%d %s", index, j, strings.Repeat("x", 2048))
			}
		}(i)
	}
	done := make(chan struct{})
	go func() { r.Stop(); group.Wait(); close(done) }()
	select {
	case <-done:
	case <-time.After(5 * time.Second):
		t.Fatal("stop blocked behind subscriber")
	}
	if r.Command(ControlRequest{Command: "logs"}).Error != "notRunning" {
		t.Fatal("stopped runtime remained readable")
	}
	next, err := StartRuntime(staticConfiguration(), t.TempDir(), "")
	if err != nil {
		t.Fatal(err)
	}
	defer next.Stop()
	page := next.Command(ControlRequest{Command: "logs"}).Logs
	if page == nil || page.StreamID == oldStream {
		t.Fatal(fmt.Sprintf("stream not isolated: %+v", page))
	}
}

func TestLogClassificationCountersStaySanitized(t *testing.T) {
	r, err := StartRuntime(staticConfiguration(), t.TempDir(), "")
	if err != nil {
		t.Fatal(err)
	}
	defer r.Stop()
	L.Infoln("[TCP] 198.18.0.1:50000 --> secret.example.invalid:443 match DomainSuffix using REJECT")
	L.Warnln("[UDP] dial secret-node --> secret.example.invalid:443 error: dial udp4 1.2.3.4:443: no route to host")
	L.Warnln("[TCP] dial DIRECT --> [2001:db8::1]:443 error: dial tcp6 [2001:db8::1]:443: no route to host")
	L.Warnln("[TCP] dial secret-node --> secret.example.invalid:443 error: read tcp: connection reset by peer")
	awaitLog(t, r, "tcp")
	// 等待订阅协程处理完上述 4 条事件
	for deadline := time.Now().Add(2 * time.Second); time.Now().Before(deadline); {
		summary := r.NetworkDiagnosticSummary()
		if strings.Contains(summary, "rej=1") && strings.Contains(summary, "nr=2") &&
			strings.Contains(summary, "nr6=1") && strings.Contains(summary, "nr4=1") &&
			strings.Contains(summary, "nrD=1") && strings.Contains(summary, "nrP=1") &&
			strings.Contains(summary, "rst=1") {
			if strings.Contains(summary, "secret") || strings.Contains(summary, "example") || strings.Contains(summary, "2001:db8") {
				t.Fatalf("diagnostic summary leaked sensitive content: %s", summary)
			}
			return
		}
		time.Sleep(time.Millisecond)
	}
	t.Fatalf("expected rej/nr/nr6/nr4/nrD/nrP/rst counters, got %q", r.NetworkDiagnosticSummary())
}
