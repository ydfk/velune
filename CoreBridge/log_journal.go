package corebridge

import (
	"fmt"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	L "github.com/metacubex/mihomo/log"
)

const MaxLogRecords = 256

type LogEntry struct {
	Sequence               int64  `json:"sequence"`
	RecordedAtMilliseconds int64  `json:"recordedAtMilliseconds"`
	Level                  string `json:"level"`
	Kind                   string `json:"kind"`
	Reason                 string `json:"reason"`
}
type LogPage struct {
	StreamID       string     `json:"streamID"`
	Items          []LogEntry `json:"items"`
	Retained       int        `json:"retained"`
	Total          int        `json:"total"`
	LatestSequence int64      `json:"latestSequence"`
	NextBefore     *int64     `json:"nextBefore,omitempty"`
	Evicted        int64      `json:"evicted"`
	ClearedThrough int64      `json:"clearedThrough"`
	CaptureLevel   string     `json:"captureLevel"`
}
type LogSettings struct {
	Level string `json:"level"`
}
type logJournal struct {
	mu                       sync.Mutex
	streamID                 string
	entries                  [MaxLogRecords]LogEntry
	start, count             int
	latest, evicted, cleared int64
	level                    L.LogLevel
	stop                     func()
	tcpWarn                  atomic.Int64
	udpWarn                  atomic.Int64
	dnsWarn                  atomic.Int64
	rejectCount              atomic.Int64
	errTimeout               atomic.Int64
	errRefused               atomic.Int64
	errReset                 atomic.Int64
	errUnreachable           atomic.Int64
	errUnreachableV6         atomic.Int64
	errUnreachableV4         atomic.Int64
	errUnreachableDirect     atomic.Int64
	errUnreachableProxy      atomic.Int64
	errTLS                   atomic.Int64
	errResolve               atomic.Int64
	onDNSWarning             func()
	lastDNSResetNs           atomic.Int64
}

// setDNSWarningHook 注册 DNS 警告触发的限流自愈回调（如重置上游加密 DNS 连接池）。
func (j *logJournal) setDNSWarningHook(fn func()) {
	j.mu.Lock()
	j.onDNSWarning = fn
	j.mu.Unlock()
}

func newLogJournal(streamID string) *logJournal {
	journal := &logJournal{streamID: streamID, level: L.INFO}
	subscription := L.Subscribe()
	done := make(chan struct{})
	go func() {
		defer close(done)
		for event := range subscription {
			journal.accept(event)
		}
	}()
	// 消费者一直排空至关闭；不能先让消费者退出再等待持锁的 UnSubscribe。
	journal.stop = func() { L.UnSubscribe(subscription); <-done }
	return journal
}
func logLevel(value string) (L.LogLevel, bool) {
	switch value {
	case "debug":
		return L.DEBUG, true
	case "info", "":
		return L.INFO, true
	case "warning":
		return L.WARNING, true
	case "error":
		return L.ERROR, true
	}
	return L.SILENT, false
}
func (j *logJournal) accept(event L.Event) {
	if event.LogLevel < L.DEBUG || event.LogLevel > L.ERROR {
		return
	}
	kind, reason := classifyLog(event)
	j.countClassification(event.LogLevel, kind, reason)
	if reason == "unreachable" && event.LogLevel >= L.WARNING {
		j.countUnreachableDetail(event.Payload)
	}
	if event.LogLevel >= L.WARNING && kind == "dns" {
		j.triggerDNSWarningHook()
	}
	j.append(event.LogLevel, kind, reason)
}

func (j *logJournal) triggerDNSWarningHook() {
	j.mu.Lock()
	hook := j.onDNSWarning
	j.mu.Unlock()
	if hook == nil {
		return
	}
	const cooldownNs = int64(15 * time.Second)
	nowNs := time.Now().UnixNano()
	lastNs := j.lastDNSResetNs.Load()
	if lastNs != 0 && nowNs-lastNs < cooldownNs {
		return
	}
	if !j.lastDNSResetNs.CompareAndSwap(lastNs, nowNs) {
		return
	}
	// 异步触发重置，避免在日志消费协程内阻塞或重入 Mihomo 日志锁。
	go hook()
}

// countUnreachableDetail 仅在内存累加脱敏的 IP 协议族与直连/代理分类计数，绝不保存原始文本、域名或地址。
func (j *logJournal) countUnreachableDetail(payload string) {
	if len(payload) > 1024 {
		payload = payload[:1024]
	}
	lower := strings.ToLower(payload)
	if strings.Contains(lower, "tcp6") || strings.Contains(lower, "udp6") || strings.Contains(lower, "]:") {
		j.errUnreachableV6.Add(1)
	} else {
		j.errUnreachableV4.Add(1)
	}
	if strings.Contains(lower, "dial direct ") {
		j.errUnreachableDirect.Add(1)
	} else {
		j.errUnreachableProxy.Add(1)
	}
}

func (j *logJournal) countClassification(level L.LogLevel, kind, reason string) {
	if reason == "reject" {
		j.rejectCount.Add(1)
	}
	if level < L.WARNING {
		return
	}
	switch kind {
	case "tcp":
		j.tcpWarn.Add(1)
	case "udp":
		j.udpWarn.Add(1)
	case "dns":
		j.dnsWarn.Add(1)
	}
	switch reason {
	case "timeout":
		j.errTimeout.Add(1)
	case "refused":
		j.errRefused.Add(1)
	case "reset":
		j.errReset.Add(1)
	case "unreachable":
		j.errUnreachable.Add(1)
	case "tls":
		j.errTLS.Add(1)
	case "resolve":
		j.errResolve.Add(1)
	}
}

func (j *logJournal) summaryCounters() string {
	var parts []string
	appendIf := func(key string, v int64) {
		if v > 0 {
			parts = append(parts, fmt.Sprintf("%s=%d", key, v))
		}
	}
	appendIf("tcpW", j.tcpWarn.Load())
	appendIf("udpW", j.udpWarn.Load())
	appendIf("dnsW", j.dnsWarn.Load())
	appendIf("rej", j.rejectCount.Load())
	appendIf("to", j.errTimeout.Load())
	appendIf("ref", j.errRefused.Load())
	appendIf("rst", j.errReset.Load())
	appendIf("nr", j.errUnreachable.Load())
	if j.errUnreachable.Load() > 0 {
		appendIf("nr6", j.errUnreachableV6.Load())
		appendIf("nr4", j.errUnreachableV4.Load())
		appendIf("nrD", j.errUnreachableDirect.Load())
		appendIf("nrP", j.errUnreachableProxy.Load())
	}
	appendIf("tls", j.errTLS.Load())
	appendIf("res", j.errResolve.Load())
	return strings.Join(parts, " ")
}
func (j *logJournal) append(level L.LogLevel, kind, reason string) {
	j.mu.Lock()
	defer j.mu.Unlock()
	if level < j.level {
		return
	}
	j.latest++
	entry := LogEntry{Sequence: j.latest, RecordedAtMilliseconds: time.Now().UnixMilli(), Level: level.String(), Kind: kind, Reason: reason}
	if j.count == MaxLogRecords {
		j.entries[j.start] = entry
		j.start = (j.start + 1) % MaxLogRecords
		j.evicted++
	} else {
		j.entries[(j.start+j.count)%MaxLogRecords] = entry
		j.count++
	}
}
func (j *logJournal) page(request ControlRequest) *LogPage {
	j.mu.Lock()
	defer j.mu.Unlock()
	level, _ := logLevel(request.LogLevel)
	page := &LogPage{StreamID: j.streamID, Items: []LogEntry{}, Retained: j.count, LatestSequence: j.latest, Evicted: j.evicted, ClearedThrough: j.cleared, CaptureLevel: j.level.String()}
	for index := j.count - 1; index >= 0; index-- {
		entry := j.entries[(j.start+index)%MaxLogRecords]
		entryLevel, _ := logLevel(entry.Level)
		if entryLevel < level {
			continue
		}
		page.Total++
		if request.LogBefore > 0 && entry.Sequence >= request.LogBefore {
			continue
		}
		if len(page.Items) == controlLimit(request) {
			if page.NextBefore == nil {
				cursor := page.Items[len(page.Items)-1].Sequence
				page.NextBefore = &cursor
			}
			continue
		}
		page.Items = append(page.Items, entry)
	}
	return page
}
func (j *logJournal) setLevel(value string) *LogSettings {
	level, _ := logLevel(value)
	j.mu.Lock()
	j.level = level
	j.mu.Unlock()
	return &LogSettings{Level: level.String()}
}
func (j *logJournal) clear() {
	j.mu.Lock()
	defer j.mu.Unlock()
	j.entries = [MaxLogRecords]LogEntry{}
	j.start = 0
	j.count = 0
	j.evicted = 0
	j.cleared = j.latest
}
