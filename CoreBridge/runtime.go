package corebridge

import (
	"context"
	"errors"
	"github.com/gofrs/uuid/v5"
	L "github.com/metacubex/mihomo/log"
	"os"
	"path/filepath"
	"sync"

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
	logs           *logJournal
	flow           *PacketFlow
	stack          tun.Stack
	packetSession  *tunnel.PacketSession
	geo            *geoScope
	configuration  *config.Config
	changes        []string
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
	parsed, scope, changes, err := prepareConfiguration(content, directory, "")
	defer scope.close()
	if parsed != nil {
		closeConfiguration(parsed)
	}
	return changes, err
}

func StartRuntime(content []byte, directory, outboundInterface string) (*Runtime, error) {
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
	cfg, scope, changes, err := prepareConfiguration(content, directory, outboundInterface)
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
	flow, err := NewPacketFlow(256)
	if err != nil {
		return nil, err
	}
	stack, err := newPacketStack(flow, packetSession)
	if err != nil {
		flow.Close()
		return nil, err
	}
	applyCoreConfiguration(cfg)
	if err = stack.Start(); err != nil {
		packetSession.Cancel()
		flow.Close()
		stack.Close()
		packetSession.StopAndWait()
		tunnel.OnSuspend()
		executor.Shutdown()
		return nil, err
	}
	controlContext, controlCancel := context.WithCancel(packetSession.Context())
	runtime := &Runtime{geo: scope, logs: journal, controlContext: controlContext, controlCancel: controlCancel, controlSlots: make(chan struct{}, 4), flow: flow, stack: stack, packetSession: packetSession, configuration: cfg, changes: changes}
	runtime.uploadBase, runtime.downloadBase = statistic.DefaultManager.Total()
	journal.append(L.INFO, "runtimeReady", "none")
	activeRuntime = runtime
	committed = true
	return runtime, nil
}

func (r *Runtime) PushPacket(packet []byte) error { return r.flow.PushInput(packet) }

func (r *Runtime) PullPacket(ctx context.Context) ([]byte, error) {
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
	r.flow.Close()
	err := r.stack.Close()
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
