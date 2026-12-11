package corebridge

import (
	"sync"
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
	j.append(event.LogLevel, kind, reason)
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
