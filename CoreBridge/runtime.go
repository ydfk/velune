package corebridge

import (
	"context"
	"errors"
	"github.com/gofrs/uuid/v5"
	L "github.com/metacubex/mihomo/log"
	"os"
	"path/filepath"
	goruntime "runtime"
	"runtime/debug"
	"sync"
	"time"

	"github.com/metacubex/mihomo/component/dialer"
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
	proxy          *localProxy
	logs           *logJournal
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
	return startCore(content, directory, outboundInterface, progress, false)
}

func startCore(content []byte, directory, outboundInterface string, progress func(int), local bool) (*Runtime, error) {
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
	cfg, scope, changes, groupOrder, err := prepareConfiguration(content, directory, outboundInterface, local, true)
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
	if local {
		proxy, err = bindLocalProxy()
		if err != nil {
			return nil, err
		}
		applyCoreConfiguration(cfg)
	} else {
		progress(2)
		flow, err = NewPacketFlow(256)
		if err != nil {
			return nil, err
		}
		stack, err = newPacketStack(flow, packetSession)
		if err != nil {
			flow.Close()
			return nil, err
		}
		progress(3)
		applyCoreConfiguration(cfg)
		progress(4)
		if err = stack.Start(); err != nil {
			packetSession.Cancel()
			flow.Close()
			stack.Close()
			packetSession.StopAndWait()
			tunnel.OnSuspend()
			executor.Shutdown()
			return nil, err
		}
	}
	controlContext, controlCancel := context.WithCancel(packetSession.Context())
	runtime := &Runtime{proxy: proxy, geo: scope, logs: journal, controlContext: controlContext, controlCancel: controlCancel, controlSlots: make(chan struct{}, 4), flow: flow, stack: stack, packetSession: packetSession, configuration: cfg, changes: changes, groupOrder: groupOrder, outboundName: outboundInterface}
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

func (r *Runtime) Adaptations() []string {
	coreMu.Lock()
	defer coreMu.Unlock()
	return append([]string(nil), r.changes...)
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
	var err error
	if r.proxy != nil {
		r.proxy.close()
	} else {
		r.flow.Close()
		err = r.stack.Close()
	}
	r.packetSession.StopAndWait()
	statistic.DefaultManager.Range(func(connection statistic.Tracker) bool { connection.Close(); return true })
	r.controlJobs.Wait()
	resolver.ResetConnection()
	executor.Shutdown()
	closeConfiguration(r.configuration)
	r.geo.close()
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

// UpdateOutboundInterface 在物理网卡变更（如 Wi-Fi 与蜂窝切换、锁屏唤醒）后刷新内核出口与缓存。
func (r *Runtime) UpdateOutboundInterface(name string) {
	if name == "" {
		return
	}
	coreMu.Lock()
	defer coreMu.Unlock()
	if activeRuntime != r || r.outboundName == name {
		return
	}
	r.outboundName = name
	dialer.DefaultInterface.Store(name)
	iface.FlushCache()
	resolver.ResetConnection()
	if r.logs != nil {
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

// monitorMemory 在 iOS 隧道运行期间低频归还空闲堆内存页，降低后台触发 Jetsam 的概率。
func (r *Runtime) monitorMemory() {
	ticker := time.NewTicker(60 * time.Second)
	defer ticker.Stop()
	var stats goruntime.MemStats
	for {
		select {
		case <-r.controlContext.Done():
			return
		case <-ticker.C:
			goruntime.ReadMemStats(&stats)
			if stats.HeapSys > stats.HeapReleased && (stats.HeapSys-stats.HeapReleased) > 14<<20 {
				debug.FreeOSMemory()
			}
		}
	}
}

// ReleaseIdleMemory 主动触发 GC 并把空闲物理内存页归还给系统。
func ReleaseIdleMemory() {
	goruntime.GC()
	debug.FreeOSMemory()
}
