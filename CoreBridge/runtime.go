package corebridge

import (
	"context"
	"errors"
	"fmt"
	"github.com/gofrs/uuid/v5"
	L "github.com/metacubex/mihomo/log"
	"io"
	"os"
	"path/filepath"
	goruntime "runtime"
	"runtime/debug"
	"sort"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/metacubex/mihomo/component/dialer"
	"github.com/metacubex/mihomo/component/geodata"
	"github.com/metacubex/mihomo/component/iface"
	"github.com/metacubex/mihomo/component/resolver"
	"github.com/metacubex/mihomo/config"
	"github.com/metacubex/mihomo/hub/executor"
	"github.com/metacubex/mihomo/tunnel"
	"github.com/metacubex/mihomo/tunnel/statistic"
	tun "github.com/metacubex/sing-tun"
)

// Mihomo 使用进程级状态，所有校验、应用和停止由同一把锁串行化。
var coreMu sync.Mutex
var activeRuntime *Runtime
var ErrAlreadyRunning = errors.New("a Mihomo runtime is already active")
var ErrNotRunning = errors.New("runtime is not running")

type Runtime struct {
	proxy           *localProxy
	nativeTun       io.Closer
	nativeTunDevice string
	logs            *logJournal
	flow           *PacketFlow
	stack          tun.Stack
	packetSession  *tunnel.PacketSession
	geo            *geoScope
	configuration  *config.Config
	changes        []string
	groupOrder     []string
	outboundName   string
	controlContext context.Context
	controlCancel  context.CancelFunc
	controlSlots   chan struct{}
	controlJobs    sync.WaitGroup
	uploadBase     int64
	downloadBase   int64
	dnsDrops       *atomic.Int64
	udpDrops       *atomic.Int64
}

func ValidateConfiguration(content []byte, directory string) ([]string, error) {
	coreMu.Lock()
	defer coreMu.Unlock()
	if activeRuntime != nil {
		return nil, ErrAlreadyRunning
	}
	parsed, scope, changes, _, err := prepareConfiguration(content, directory, "", false, false)
	defer scope.close()
	if parsed != nil {
		closeConfiguration(parsed)
	}
	return changes, err
}

func StartRuntime(content []byte, directory, outboundInterface string) (*Runtime, error) {
	return StartWithProgress(content, directory, outboundInterface, func(int) {})
}

// 仅在启动期间同步报告阶段编号，协助定位扩展在握手前中止的位置。
func StartWithProgress(content []byte, directory, outboundInterface string, progress func(int)) (*Runtime, error) {
	return StartWithTrace(content, directory, outboundInterface, progress, nil)
}

// StartWithTrace 在启动期间同步报告阶段编号与脱敏内存/耗时轨迹，便于定位扩展启动被杀的具体步骤。
func StartWithTrace(content []byte, directory, outboundInterface string, progress func(int), trace func(string)) (*Runtime, error) {
	return startCoreWithOptionsTraced(content, directory, outboundInterface, progress, trace, false, 0, false)
}

func startCore(content []byte, directory, outboundInterface string, progress func(int), local bool) (*Runtime, error) {
	return startCoreWithOptionsTraced(content, directory, outboundInterface, progress, nil, local, 0, false)
}

func startCoreWithOptions(content []byte, directory, outboundInterface string, progress func(int), local bool, localPort int, allowLAN bool) (*Runtime, error) {
	return startCoreWithOptionsTraced(content, directory, outboundInterface, progress, nil, local, localPort, allowLAN)
}

func startCoreWithOptionsTraced(content []byte, directory, outboundInterface string, progress func(int), trace func(string), local bool, localPort int, allowLAN bool) (*Runtime, error) {
	coreMu.Lock()
	defer coreMu.Unlock()
	if activeRuntime != nil {
		return nil, ErrAlreadyRunning
	}
	if !filepath.IsAbs(directory) {
		return nil, ErrConfiguration
	}
	if err := os.MkdirAll(directory, 0700); err != nil {
		return nil, errors.New("configuration directory unavailable")
	}
	journal := newLogJournal(uuid.Must(uuid.NewV4()).String())
	journal.setDNSWarningHook(func() { resolver.ResetConnection() })
	journal.append(L.INFO, "runtimeStarting", "none")
	committed := false
	defer func() {
		if !committed {
			journal.stop()
		}
	}()
	packetSession, err := tunnel.BeginPacketSession()
	if err != nil {
		return nil, err
	}
	defer func() {
		if !committed {
			packetSession.StopAndWait()
		}
	}()
	progress(1)
	cfg, scope, changes, groupOrder, err := prepareConfigurationTraced(content, directory, outboundInterface, local, true, trace)
	defer func() {
		if !committed {
			packetSession.StopAndWait()
			if cfg != nil {
				closeConfiguration(cfg)
			}
			scope.close()
		}
	}()
	if err != nil {
		return nil, err
	}
	var proxy *localProxy
	var flow *PacketFlow
	var stack tun.Stack
	dnsDrops := new(atomic.Int64)
	udpDrops := new(atomic.Int64)
	if local {
		proxy, err = bindLocalProxy(localPort, allowLAN)
		if err != nil {
			return nil, err
		}
		applyCoreConfiguration(cfg)
	} else {
		progress(2)
		emitTrace(trace, fmt.Sprintf("stack_new %s", traceFormatHeap()))
		flow, err = NewPacketFlow(512)
		if err != nil {
			return nil, err
		}
		stack, err = newPacketStack(flow, packetSession, cfg.General.IPv6, dnsDrops, udpDrops)
		if err != nil {
			flow.Close()
			return nil, err
		}
		progress(3)
		emitTrace(trace, fmt.Sprintf("apply_cfg_start %s", traceFormatHeap()))
		applyCoreConfiguration(cfg)
		emitTrace(trace, fmt.Sprintf("apply_cfg_done %s", traceFormatHeap()))
		progress(4)
		emitTrace(trace, fmt.Sprintf("stack_start_begin %s", traceFormatHeap()))
		if err = stack.Start(); err != nil {
			packetSession.Cancel()
			flow.Close()
			stack.Close()
			packetSession.StopAndWait()
			tunnel.OnSuspend()
			executor.Shutdown()
			return nil, err
		}
		emitTrace(trace, fmt.Sprintf("stack_start_done %s", traceFormatHeap()))
		sniffEnabled, sniffOverride := 0, 0
		if cfg.Sniffer != nil && cfg.Sniffer.Enable {
			sniffEnabled = 1
			for _, sc := range cfg.Sniffer.Sniffers {
				if sc.OverrideDest {
					sniffOverride = 1
					break
				}
			}
		}
		ipv6Flag, dnsIPv6Flag := 0, 0
		if cfg.General.IPv6 {
			ipv6Flag = 1
		}
		if cfg.DNS.IPv6 {
			dnsIPv6Flag = 1
		}
		stackName := "unknown"
		if diag, ok := stack.(packetStackDiagnostics); ok {
			stackName = diag.StackName()
		}
		emitTrace(trace, fmt.Sprintf("runtime_profile stack=%s ipv6=%d dnsMode=%s dnsIPv6=%d sniffer=%d sniffOvr=%d",
			stackName, ipv6Flag, cfg.DNS.EnhancedMode.String(), dnsIPv6Flag, sniffEnabled, sniffOverride))
	}
	controlContext, controlCancel := context.WithCancel(packetSession.Context())
	runtime := &Runtime{proxy: proxy, geo: scope, logs: journal, controlContext: controlContext, controlCancel: controlCancel, controlSlots: make(chan struct{}, 12), flow: flow, stack: stack, packetSession: packetSession, configuration: cfg, changes: changes, groupOrder: groupOrder, outboundName: outboundInterface, dnsDrops: dnsDrops, udpDrops: udpDrops}
	runtime.uploadBase, runtime.downloadBase = statistic.DefaultManager.Total()
	journal.append(L.INFO, "runtimeReady", "none")
	activeRuntime = runtime
	if proxy != nil {
		go proxy.serve()
	}
	if !local && goruntime.GOOS == "ios" {
		go runtime.monitorMemory()
	}
	committed = true
	return runtime, nil
}

func (r *Runtime) PushPacket(packet []byte) error {
	if r.flow == nil {
		return ErrNotRunning
	}
	return r.flow.PushInput(packet)
}

func (r *Runtime) PullPacket(ctx context.Context) ([]byte, error) {
	if r.flow == nil {
		return nil, ErrNotRunning
	}
	return r.flow.PullOutputContext(ctx)
}

func (r *Runtime) PullPacketBatch(ctx context.Context, dst []byte, lengths []int32, maxPackets int) (int, error) {
	if r.flow == nil {
		return 0, ErrNotRunning
	}
	return r.flow.PullBatch(ctx, dst, lengths, maxPackets)
}

func (r *Runtime) Adaptations() []string {
	coreMu.Lock()
	defer coreMu.Unlock()
	return append([]string(nil), r.changes...)
}

const (
	// 控制最坏排空耗时在 3s 内，避免触发 iOS stopTunnel 与 macOS launchd 的 5s 看门狗强杀。
	stopPacketDrainTimeout  = 2 * time.Second
	stopControlDrainTimeout = 1 * time.Second
	stopSweepInterval       = 100 * time.Millisecond
)

func closeTrackedConnections() {
	statistic.DefaultManager.Range(func(connection statistic.Tracker) bool {
		connection.Close()
		return true
	})
}

// 在等待会话排空期间周期性补关新登记的连接与解析连接池，避免取消窗口内的空闲长连接阻塞退出。
func waitPacketSessionDrained(session *tunnel.PacketSession, timeout time.Duration) bool {
	if session == nil {
		return true
	}
	drained := make(chan struct{})
	go func() {
		session.StopAndWait()
		close(drained)
	}()
	timer := time.NewTimer(timeout)
	defer timer.Stop()
	ticker := time.NewTicker(stopSweepInterval)
	defer ticker.Stop()
	for {
		select {
		case <-drained:
			return true
		case <-ticker.C:
			closeTrackedConnections()
			resolver.ResetConnection()
		case <-timer.C:
			return false
		}
	}
}

func waitGroupWithTimeout(wg *sync.WaitGroup, timeout time.Duration) bool {
	done := make(chan struct{})
	go func() {
		wg.Wait()
		close(done)
	}()
	timer := time.NewTimer(timeout)
	defer timer.Stop()
	select {
	case <-done:
		return true
	case <-timer.C:
		return false
	}
}

func (r *Runtime) Stop() error {
	coreMu.Lock()
	defer coreMu.Unlock()
	if activeRuntime != r {
		return nil
	}
	r.logs.append(L.INFO, "runtimeStopping", "none")
	r.controlCancel()
	tunnel.OnSuspend()
	r.packetSession.Cancel()
	// 必须在等待 proxy workers / packetSession 排空之前先断开所有活跃远端连接，避免空闲 Relay 死锁。
	closeTrackedConnections()
	resolver.ResetConnection()
	var err error
	if r.nativeTun != nil {
		err = r.nativeTun.Close()
	}
	if r.proxy != nil {
		r.proxy.close()
	}
	if r.flow != nil {
		r.flow.Close()
	}
	if r.stack != nil {
		err = r.stack.Close()
	}
	closeTrackedConnections()
	resolver.ResetConnection()
	drained := waitPacketSessionDrained(r.packetSession, stopPacketDrainTimeout)
	closeTrackedConnections()
	controlsDrained := waitGroupWithTimeout(&r.controlJobs, stopControlDrainTimeout)
	resolver.ResetConnection()
	executor.Shutdown()
	closeConfiguration(r.configuration)
	// 仅在全部后台任务确认排空后释放 mmap 资源，防止残留协程读到已卸载内存触发崩溃。
	if drained && controlsDrained {
		r.geo.close()
	}
	if (!drained || !controlsDrained) && err == nil {
		err = context.DeadlineExceeded
	}
	r.logs.stop()
	activeRuntime = nil
	return err
}

// DNSReady 用于扩展拒绝没有隧道 DNS 服务的原型配置，避免假连接。
func (r *Runtime) DNSReady() bool {
	coreMu.Lock()
	defer coreMu.Unlock()
	return activeRuntime == r && r.configuration.DNS.Enable
}

// IPv6Enabled 返回当前运行配置是否显式开启了 IPv6，供 Apple 隧道层决定是否下发 IPv6 默认路由。
func (r *Runtime) IPv6Enabled() bool {
	coreMu.Lock()
	defer coreMu.Unlock()
	return activeRuntime == r && r.configuration.General.IPv6
}

// NetworkDiagnosticSummary 返回脱敏的紧凑网络错误与队列丢包计数；全部为零时返回空串。
func (r *Runtime) NetworkDiagnosticSummary() string {
	if r == nil {
		return ""
	}
	parts := []string{}
	if r.logs != nil {
		if summary := r.logs.summaryCounters(); summary != "" {
			parts = append(parts, summary)
		}
	}
	if r.dnsDrops != nil {
		if dd := r.dnsDrops.Load(); dd > 0 {
			parts = append(parts, fmt.Sprintf("dd=%d", dd))
		}
	}
	if r.udpDrops != nil {
		if ud := r.udpDrops.Load(); ud > 0 {
			parts = append(parts, fmt.Sprintf("ud=%d", ud))
		}
	}
	if r.flow != nil {
		if od := r.flow.OutgoingDrops(); od > 0 {
			parts = append(parts, fmt.Sprintf("od=%d", od))
		}
	}
	if diag, ok := r.stack.(packetStackDiagnostics); ok {
		if td := diag.TCPDrops(); td > 0 {
			parts = append(parts, fmt.Sprintf("td=%d", td))
		}
	}
	var mem goruntime.MemStats
	goruntime.ReadMemStats(&mem)
	if mem.StackInuse >= 4<<20 {
		parts = append(parts, fmt.Sprintf("st=%.1fM", float64(mem.StackInuse)/1048576.0))
	}
	return strings.Join(parts, " ")
}

// GoroutineSpikeSummary 采样当前协程栈顶业务函数短名，仅包含符号名与计数（完全脱敏）。
func GoroutineSpikeSummary() string {
	var mem goruntime.MemStats
	goruntime.ReadMemStats(&mem)
	records := make([]goruntime.StackRecord, 512)
	total, ok := goruntime.GoroutineProfile(records)
	if !ok && total > len(records) {
		retrySize := total + 64
		if retrySize > 2048 {
			retrySize = 2048
		}
		if retrySize > len(records) {
			records = make([]goruntime.StackRecord, retrySize)
			total, ok = goruntime.GoroutineProfile(records)
		}
	}
	if !ok {
		summary := fmt.Sprintf("st=%.1fM gr=%d top=overflow", float64(mem.StackInuse)/1048576.0, total)
		if len(summary) > 120 {
			summary = summary[:120]
		}
		return summary
	}
	sampleCount := total
	if sampleCount > len(records) {
		sampleCount = len(records)
	}
	counts := make(map[string]int, 32)
	for i := range sampleCount {
		name := summarizeGoroutineStack(records[i].Stack())
		counts[name]++
	}
	type entry struct {
		name  string
		count int
	}
	items := make([]entry, 0, len(counts))
	for name, count := range counts {
		items = append(items, entry{name: name, count: count})
	}
	sort.Slice(items, func(i, j int) bool {
		if items[i].count != items[j].count {
			return items[i].count > items[j].count
		}
		return items[i].name < items[j].name
	})
	if len(items) > 3 {
		items = items[:3]
	}
	topParts := make([]string, 0, len(items))
	for _, item := range items {
		topParts = append(topParts, fmt.Sprintf("%s:%d", item.name, item.count))
	}
	topText := "none"
	if len(topParts) > 0 {
		topText = strings.Join(topParts, ",")
	}
	summary := fmt.Sprintf("st=%.1fM top=%s", float64(mem.StackInuse)/1048576.0, topText)
	if len(summary) > 120 {
		summary = summary[:120]
	}
	return summary
}

func summarizeGoroutineStack(stack []uintptr) string {
	frames := goruntime.CallersFrames(stack)
	fallback := ""
	for {
		frame, more := frames.Next()
		fn := frame.Function
		if fn != "" {
			if fallback == "" && !strings.HasPrefix(fn, "runtime.") {
				fallback = sanitizeFrameSymbol(fn)
			}
			if !shouldSkipGoroutineFrame(fn) {
				return sanitizeFrameSymbol(fn)
			}
		}
		if !more {
			break
		}
	}
	if fallback != "" {
		return fallback
	}
	return "runtime"
}

func shouldSkipGoroutineFrame(fn string) bool {
	for _, prefix := range []string{
		"runtime.",
		"internal/",
		"syscall.",
		"sync.",
		"time.",
		"reflect.",
		"io.",
		"bufio.",
		"context.",
		"net.(*netFD)",
		"net.(*conn)",
		"os.(*File)",
	} {
		if strings.HasPrefix(fn, prefix) {
			return true
		}
	}
	return false
}

func sanitizeFrameSymbol(fn string) string {
	trimmed := fn
	for _, prefix := range []string{
		"github.com/metacubex/mihomo/",
		"github.com/metacubex/",
		"velune.local/",
	} {
		trimmed = strings.TrimPrefix(trimmed, prefix)
	}
	if slash := strings.LastIndexByte(trimmed, '/'); slash >= 0 && slash+1 < len(trimmed) {
		trimmed = trimmed[slash+1:]
	}
	var out strings.Builder
	out.Grow(len(trimmed))
	for i := 0; i < len(trimmed) && out.Len() < 28; i++ {
		ch := trimmed[i]
		if (ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') || (ch >= '0' && ch <= '9') || ch == '_' || ch == '.' {
			out.WriteByte(ch)
		}
	}
	if out.Len() == 0 {
		return "unknown"
	}
	return out.String()
}

// UpdateOutboundInterface 在物理网卡变更或同名接口重连（如锁屏唤醒、切换路由器/基站）后刷新内核出口与缓存。
func (r *Runtime) UpdateOutboundInterface(name string) {
	if name == "" {
		return
	}
	coreMu.Lock()
	defer coreMu.Unlock()
	if activeRuntime != r {
		return
	}
	changed := r.outboundName != name
	if changed {
		r.outboundName = name
		dialer.DefaultInterface.Store(name)
	}
	iface.FlushCache()
	resolver.ResetConnection()
	if changed && r.logs != nil {
		r.logs.append(L.INFO, "runtimeReady", "none")
	}
}

// SetSuspended 在系统休眠与唤醒时同步切换内核活跃状态，避免后台唤醒后继续复用失效连接。
func (r *Runtime) SetSuspended(suspended bool) {
	coreMu.Lock()
	defer coreMu.Unlock()
	if activeRuntime != r {
		return
	}
	if suspended {
		tunnel.OnSuspend()
		return
	}
	tunnel.OnRunning()
	iface.FlushCache()
	resolver.ResetConnection()
}

// RuntimeMemoryStats 记录零分配的内核内存与活跃度快照，仅含数值用于脱敏诊断。
type RuntimeMemoryStats struct {
	HeapAlloc         uint64
	HeapInuse         uint64
	HeapUnreleased    uint64
	Goroutines        int32
	ActiveConnections int32
}

// ReadRuntimeMemoryStats 读取当前进程的 Go 堆内存、协程数与活跃连接计数，不分配字符串或切片。
func ReadRuntimeMemoryStats(_ *Runtime) RuntimeMemoryStats {
	var mem goruntime.MemStats
	goruntime.ReadMemStats(&mem)
	var unreleased uint64
	if mem.HeapSys > mem.HeapReleased {
		unreleased = mem.HeapSys - mem.HeapReleased
	}
	var connections int32
	statistic.DefaultManager.Range(func(_ statistic.Tracker) bool {
		connections++
		return true
	})
	return RuntimeMemoryStats{
		HeapAlloc:         mem.HeapAlloc,
		HeapInuse:         mem.HeapInuse,
		HeapUnreleased:    unreleased,
		Goroutines:        int32(goruntime.NumGoroutine()),
		ActiveConnections: connections,
	}
}

// monitorMemory 在 iOS 隧道运行期间低频归还空闲堆内存页，降低后台触发 Jetsam 的概率。
func (r *Runtime) monitorMemory() {
	ticker := time.NewTicker(15 * time.Second)
	defer ticker.Stop()
	var stats goruntime.MemStats
	for {
		select {
		case <-r.controlContext.Done():
			return
		case <-ticker.C:
			goruntime.ReadMemStats(&stats)
			idleUnreleased := stats.HeapIdle > stats.HeapReleased && (stats.HeapIdle-stats.HeapReleased) > 2<<20
			activeHigh := stats.HeapSys > stats.HeapReleased && (stats.HeapSys-stats.HeapReleased) > 14<<20
			if idleUnreleased || activeHigh {
				debug.FreeOSMemory()
			}
		}
	}
}

// TrimMemory 仅释放未编译的 GeoSite 原始中间切片（保留运行期必需的已编译 Matcher 缓存），
// 并在激进模式下额外刷新接口与 DNS 连接缓存，随后触发 GC 并归还空闲物理页。
func TrimMemory(aggressive bool) {
	geoSettingsMutex.Lock()
	geodata.ClearGeoSiteRawListCache()
	geoSettingsMutex.Unlock()
	if aggressive {
		iface.FlushCache()
		resolver.ResetConnection()
	}
	goruntime.GC()
	debug.FreeOSMemory()
}

func contextWithParent(parent context.Context) (context.Context, context.CancelFunc) {
	return context.WithCancel(parent)
}

// ReleaseIdleMemory 主动清理空闲缓存并把物理内存页归还给系统。
func ReleaseIdleMemory() {
	TrimMemory(false)
}
