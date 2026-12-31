import Foundation
import Network
import NetworkExtension
#if os(iOS) && canImport(WidgetKit)
import WidgetKit
#endif

private enum TunnelSetupError: Error {
    case missingConfiguration
    case noPhysicalInterface
}

private struct StartTunnelOptions: Sendable {
    let attemptID: UUID?
    let launchSource: String
    let hasRequestedIdentity: Bool
    let requestedProfile: UUID?
    let requestedRevision: UUID?

    init(options: [String: NSObject]?) {
        self.attemptID = (options?["attemptID"] as? String).flatMap(UUID.init(uuidString:))
        self.launchSource = (options?["revisionID"] != nil) ? "app" : "system"
        self.hasRequestedIdentity = options?["profileID"] != nil || options?["revisionID"] != nil
        self.requestedProfile = (options?["profileID"] as? String).flatMap(UUID.init(uuidString:))
        self.requestedRevision = (options?["revisionID"] as? String).flatMap(UUID.init(uuidString:))
    }
}

private struct UncheckedSendableBox<Value>: @unchecked Sendable {
    let value: Value
}

/// 单次唤醒门闸：用于在受控超时内等待内核异步排空，避免阻塞 stopTunnel 与触发系统看门狗。
private final class StopCompletionGate: @unchecked Sendable {
    private let lock = NSLock()
    private var finished = false
    private var continuation: CheckedContinuation<Void, Never>?

    func install(_ continuation: CheckedContinuation<Void, Never>) {
        let shouldResume = lock.withLock { () -> Bool in
            if finished { return true }
            self.continuation = continuation
            return false
        }
        if shouldResume {
            continuation.resume()
        }
    }

    func finish() {
        let target = lock.withLock { () -> CheckedContinuation<Void, Never>? in
            guard !finished else { return nil }
            finished = true
            let current = continuation
            continuation = nil
            return current
        }
        target?.resume()
    }
}

final class PacketTunnelProvider: NEPacketTunnelProvider, @unchecked Sendable {
    private let lifecycle: TunnelLifecycle
    private let controls: ProviderControlService
    private let monitorLock = NSLock()
    private var pathMonitor: NWPathMonitor?
    private var currentOutboundInterface: String?
    private var lastPathSatisfied = true
    private var memoryPressureSource: DispatchSourceMemoryPressure?
    private var lastMemoryTrimUptime: TimeInterval = 0
    private var lastGoroutineSpikeUptime: TimeInterval = 0
    private var heartbeatTimer: DispatchSourceTimer?
    private var sessionStartUptime: TimeInterval = 0
    private var lastSleepUptime: TimeInterval = 0
    private var lastHeartbeatPhysBytes: UInt64 = 0
    private var heartbeatTickCount = 0
    private var activeContainer: URL?
    private var activePump: PacketPump?

    override init() {
        let lifecycle = TunnelLifecycle()
        self.lifecycle = lifecycle
        controls = ProviderControlService(lifecycle: lifecycle)
        super.init()
    }

    override func startTunnel(options: [String: NSObject]? = nil, completionHandler: @escaping (Error?) -> Void) {
        // 同步提取 Sendable 参数后转入私有 async 流程，规避 Xcode 26.3 (Swift 6.2.4) 生成 @objc async thunk 时的 IRGen 崩溃。
        let request = StartTunnelOptions(options: options)
        let completion = UncheckedSendableBox(value: completionHandler)
        Task {
            do {
                try await self.performStartTunnel(request)
                completion.value(nil)
            } catch {
                completion.value(error)
            }
        }
    }

    private func performStartTunnel(_ request: StartTunnelOptions) async throws {
        let token = try lifecycle.begin()
        var pendingRuntime: PacketRuntime?
        var pendingRouting: DeviceRoutingRuntime?
        var stageTimings: [StageTiming] = []
        var activeStageStart = Int64(ProcessInfo.processInfo.systemUptime * 1000)
        var currentAttemptStage = AttemptStage.snapshotRead
        var detectedInterfaceType: String?
        var stagedResourceCount: Int?
        var stagedResourceBytes: Int?
        var traceRevision: UUID?
        let attemptID = request.attemptID
        let launchSource = request.launchSource
        var journalContainer: URL?

        func monotonicMs() -> Int64 { Int64(ProcessInfo.processInfo.systemUptime * 1000) }
        func closeCurrentStage(succeeded: Bool, error: (any Error)? = nil, detailCode: String? = nil) {
            let ns = error.map { $0 as NSError }
            stageTimings.append(StageTiming(
                stage: currentAttemptStage,
                startedAtMonotonicMs: activeStageStart,
                endedAtMonotonicMs: monotonicMs(),
                succeeded: succeeded,
                errorDomain: ns?.domain,
                errorCode: ns?.code,
                detailCode: detailCode
            ))
            activeStageStart = monotonicMs()
        }

        do {
            guard let configuration = protocolConfiguration as? NETunnelProviderProtocol,
                  let group = configuration.providerConfiguration?["appGroup"] as? String,
                  group == TunnelIdentifiers.appGroup,
                  let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group)
            else { throw TunnelSetupError.missingConfiguration }

            journalContainer = container
            monitorLock.withLock {
                activeContainer = container
                sessionStartUptime = ProcessInfo.processInfo.systemUptime
                lastSleepUptime = 0
                lastHeartbeatPhysBytes = 0
                heartbeatTickCount = 0
            }
            Self.cleanupStaleRuntimeWorkspaces(in: container)
            recordJournalEvent("start_begin", detail: "launch=\(launchSource)", in: container)

            let requestedProfile = request.requestedProfile
            let requestedRevision = request.requestedRevision
            if request.hasRequestedIdentity {
                guard requestedProfile != nil, requestedRevision != nil else {
                    throw TunnelSetupError.missingConfiguration
                }
            }

            func record(_ stage: TunnelStartupTrace.Stage, error: (any Error)? = nil) {
                guard let revision = traceRevision ?? requestedRevision else { return }
                let ns = error.map { $0 as NSError }
                TunnelStartupTrace(
                    revision: revision,
                    stage: stage,
                    attemptID: attemptID,
                    interfaceType: detectedInterfaceType,
                    resourceCount: stagedResourceCount,
                    resourceBytes: stagedResourceBytes,
                    errorDomain: ns?.domain,
                    errorCode: ns?.code,
                    stages: stageTimings
                ).write(in: container)
            }

            currentAttemptStage = .interfaceWait
            activeStageStart = monotonicMs()
            traceRevision = requestedRevision
            record(.interface)
            let (interface, kind) = try await physicalInterface()
            detectedInterfaceType = kind
            closeCurrentStage(succeeded: true, detailCode: kind)

            currentAttemptStage = .snapshotRead
            record(.snapshot)
            var currentStep = TunnelStartupTrace.Stage.runtime
            let loaded: (identity: TunnelIdentity, preparation: RoutingPreparationIdentity?, runtime: PacketRuntime, resourceCount: Int, resourceBytes: Int)
            do {
                // 在独立方法作用域中完成快照读取与内核启动，确保函数返回后大份 YAML Data 立刻释放。
                loaded = try loadAndStartRuntime(
                    container: container,
                    requestedProfile: requestedProfile,
                    requestedRevision: requestedRevision,
                    outboundInterface: interface,
                    onRevisionResolved: { traceRevision = $0 },
                    onSnapshotLoaded: { count, bytes in
                        stagedResourceCount = count
                        stagedResourceBytes = bytes
                        closeCurrentStage(succeeded: true)
                        currentAttemptStage = .runtimeStage
                        record(.runtime)
                    },
                    onProgress: { stage in
                        if stage != currentStep {
                            closeCurrentStage(succeeded: true)
                        }
                        currentStep = stage
                        currentAttemptStage = stage.attemptStage
                        record(stage)
                    }
                )
                closeCurrentStage(succeeded: true)
            } catch PacketRuntimeError.alreadyRunning {
                closeCurrentStage(succeeded: false, error: PacketRuntimeError.alreadyRunning, detailCode: "runtimeBusy")
                record(.runtimeBusy, error: PacketRuntimeError.alreadyRunning)
                throw PacketRuntimeError.alreadyRunning
            } catch {
                let failStage: TunnelStartupTrace.Stage = currentStep == .runtime ? .resourceFailed : currentStep == .parsing ? .parseFailed : .stackFailed
                closeCurrentStage(succeeded: false, error: error, detailCode: failStage.rawValue)
                record(failStage, error: error)
                throw error
            }
            let identity = loaded.identity
            let preparation = loaded.preparation
            let runtime = loaded.runtime

            currentAttemptStage = .kernelDNS
            record(.dns)
            guard runtime.dnsReady else {
                closeCurrentStage(succeeded: false, error: PacketRuntimeError.invalidConfiguration, detailCode: "dnsFailed")
                record(.dnsFailed, error: PacketRuntimeError.invalidConfiguration)
                runtime.stop()
                throw PacketRuntimeError.invalidConfiguration
            }
            closeCurrentStage(succeeded: true)
            pendingRuntime = runtime

            currentAttemptStage = .routingRestore
            record(.routing)
            let routing = DeviceRoutingRuntime(core: runtime, store: DeviceRoutingStore(container: container),
                                              profileID: identity.profileID, preparation: preparation)
            pendingRouting = routing
            guard lifecycle.register(runtime, routing: routing, identity: identity, token: token) else { throw CancellationError() }
            closeCurrentStage(succeeded: true)

            let settings = NEPacketTunnelNetworkSettings(tunnelRemoteAddress: "192.0.2.1")
            let ipv4 = NEIPv4Settings(addresses: ["198.18.0.1"], subnetMasks: ["255.255.255.252"])
            ipv4.includedRoutes = [NEIPv4Route.default()]
            // 排除私网、链路本地、组播与广播网段（不含 Fake-IP 198.18.0.0/16 与隧道 DNS 198.18.0.2），减少局域网与 CDN 误进隧道。
            ipv4.excludedRoutes = [
                NEIPv4Route(destinationAddress: "10.0.0.0", subnetMask: "255.0.0.0"),
                NEIPv4Route(destinationAddress: "172.16.0.0", subnetMask: "255.240.0.0"),
                NEIPv4Route(destinationAddress: "192.168.0.0", subnetMask: "255.255.0.0"),
                NEIPv4Route(destinationAddress: "169.254.0.0", subnetMask: "255.255.0.0"),
                NEIPv4Route(destinationAddress: "224.0.0.0", subnetMask: "240.0.0.0"),
                NEIPv4Route(destinationAddress: "255.255.255.255", subnetMask: "255.255.255.255")
            ]
            settings.ipv4Settings = ipv4
            // 仅当运行配置显式启用 ipv6 时才下发 IPv6 默认路由，避免 ipv6: false 下抖音等双栈 CDN 请求落入隧道黑洞。
            let ipv6Enabled = runtime.ipv6Enabled
            if ipv6Enabled {
                let ipv6 = NEIPv6Settings(addresses: ["fdfe:dcba:9877::1"], networkPrefixLengths: [126])
                ipv6.includedRoutes = [NEIPv6Route.default()]
                ipv6.excludedRoutes = [
                    NEIPv6Route(destinationAddress: "fe80::", networkPrefixLength: 10),
                    NEIPv6Route(destinationAddress: "ff00::", networkPrefixLength: 8)
                ]
                settings.ipv6Settings = ipv6
            }
            let dns = NEDNSSettings(servers: ["198.18.0.2"])
            dns.matchDomains = [""]
            settings.dnsSettings = dns
            // 蜂窝与 VPN 外层封装场景下 1400 与 Go 协议栈 DefaultTunnelMTU 严格对齐。
            settings.mtu = 1400

            currentAttemptStage = .tunnelSettings
            record(.settings)
            do {
                try await setTunnelNetworkSettings(settings)
                closeCurrentStage(succeeded: true)
            } catch {
                closeCurrentStage(succeeded: false, error: error, detailCode: "settingsFailed")
                record(.settingsFailed, error: error)
                throw error
            }

            currentAttemptStage = .packetPump
            record(.pump)
            let created = PacketPump(flow: packetFlow, runtime: runtime) { [weak self] reason in
                guard let self else { return }
                self.recordActiveJournalEvent("pump_fail", detail: "reason=\(reason)")
                self.lifecycle.markUnhealthy()
                self.cancelTunnelWithError(PacketRuntimeError.stopped)
            }
            guard lifecycle.activate(created, token: token) else { throw CancellationError() }
            monitorLock.withLock { activePump = created }
            created.start()
            startMemoryPressureMonitoring()
            startPersistentPathMonitor(initialInterface: interface)
            startHeartbeatTimer()
            closeCurrentStage(succeeded: true)
            record(.ready)
            recordJournalEvent("start_ready", detail: "launch=\(launchSource) iface=\(kind) ipv6=\(ipv6Enabled ? 1 : 0)", in: container, runtime: runtime, pump: created)
            #if os(iOS) && canImport(WidgetKit)
            let existing = VeluneWidgetStore.load(in: container)
            VeluneWidgetStore.save(
                VeluneWidgetSnapshot(
                    phase: "connected",
                    profileName: existing?.profileName,
                    mode: existing?.mode,
                    primaryGroup: existing?.primaryGroup,
                    primaryNode: existing?.primaryNode
                ),
                in: container
            )
            // 主应用发起连接时由主应用接收 NEVPNStatusDidChange 刷新时间线，避免在 50 MiB 扩展内加载 WidgetKit XPC。
            if launchSource != "app" {
                WidgetCenter.shared.reloadAllTimelines()
            }
            #endif
        } catch {
            stopHeartbeatTimer()
            stopMemoryPressureMonitoring()
            stopPersistentPathMonitor()
            if let journalContainer {
                let ns = error as NSError
                recordJournalEvent("start_failed", detail: "stage=\(currentAttemptStage.rawValue) code=\(ns.code)", in: journalContainer, runtime: pendingRuntime)
            }
            if let pendingRouting { pendingRouting.stop() } else { pendingRuntime?.stop() }
            try? await setTunnelNetworkSettings(nil)
            lifecycle.finishFailedStart(token: token)
            monitorLock.withLock { activePump = nil }
            throw error
        }
    }

    /// 独立局部作用域读取快照并启动 Go 内核，避免大份 YAML Data 长期滞留在 startTunnel 异步状态机帧内。
    private func loadAndStartRuntime(
        container: URL,
        requestedProfile: UUID?,
        requestedRevision: UUID?,
        outboundInterface: String,
        onRevisionResolved: (UUID) -> Void,
        onSnapshotLoaded: (Int, Int) -> Void,
        onProgress: @escaping (TunnelStartupTrace.Stage) -> Void
    ) throws -> (identity: TunnelIdentity, preparation: RoutingPreparationIdentity?, runtime: PacketRuntime, resourceCount: Int, resourceBytes: Int) {
        let prepared: (identity: TunnelIdentity, preparation: RoutingPreparationIdentity?, resourceLocations: [SnapshotResourceLocation], resourceCount: Int, resourceBytes: Int, yaml: Data) = try autoreleasepool {
            let snapshot: SnapshotConfiguration
            if let requestedRevision {
                snapshot = try SnapshotReader.configuration(for: requestedRevision, in: container)
                guard snapshot.profileID == requestedProfile, snapshot.revisionID == requestedRevision else {
                    throw TunnelSetupError.missingConfiguration
                }
            } else {
                snapshot = try SnapshotReader.lastKnownGoodConfiguration(in: container)
                onRevisionResolved(snapshot.revisionID)
            }
            let identity = TunnelIdentity(profileID: snapshot.profileID, revisionID: snapshot.revisionID)
            let preparation = snapshot.sourceRevisionID.map { RoutingPreparationIdentity(sourceRevisionID: $0, yaml: snapshot.yaml) }
            let resourceLocations = snapshot.runtimeResources
            let resourceCount = resourceLocations.count
            let resourceBytes = resourceLocations.reduce(0) { $0 + $1.byteCount }
            return (identity, preparation, resourceLocations, resourceCount, resourceBytes, snapshot.yaml)
        }
        onSnapshotLoaded(prepared.resourceCount, prepared.resourceBytes)
        let yamlBytes = prepared.yaml.count
        recordJournalEvent("stage_ready", detail: "yaml=\(yamlBytes) res=\(prepared.resourceCount) resBytes=\(prepared.resourceBytes)", in: container)
        let runtime = try PacketRuntime(
            configuration: prepared.yaml,
            directory: container.appendingPathComponent("runtime", isDirectory: true),
            outboundInterface: outboundInterface,
            resourceLocations: prepared.resourceLocations,
            progress: onProgress,
            trace: { [weak self] message in
                guard let self else { return }
                self.recordJournalEvent("go_trace", detail: message, in: container)
            }
        )
        return (prepared.identity, prepared.preparation, runtime, prepared.resourceCount, prepared.resourceBytes)
    }

    override func stopTunnel(with reason: NEProviderStopReason, completionHandler: @escaping () -> Void) {
        // 使用原生 Objective-C 回调签名并在内部派发 Task，避免 Swift 6.2.4 编译器 IRGen 崩溃。
        let completion = UncheckedSendableBox(value: completionHandler)
        Task {
            await self.performStopTunnel(with: reason)
            completion.value()
        }
    }

    private func performStopTunnel(with reason: NEProviderStopReason) async {
        stopHeartbeatTimer()
        stopMemoryPressureMonitoring()
        stopPersistentPathMonitor()
        let (container, pump) = monitorLock.withLock { () -> (URL?, PacketPump?) in
            let result = (activeContainer, activePump)
            activePump = nil
            return result
        }
        let runtime = lifecycle.activeRuntime()
        if let container {
            var stopDetail = "reason=\(Self.stopReasonName(reason))"
            if let netDiag = runtime?.networkDiagnosticSummary() {
                stopDetail += " " + netDiag
            }
            recordJournalEvent("stop_tunnel", detail: stopDetail, in: container, runtime: runtime, pump: pump)
        }
        let detached = lifecycle.detachForStop()
        // 先停止收发包，再优先撤销 VPN 路由与 DNS，让系统网络立即恢复。
        detached.pump?.markStopped()
        try? await setTunnelNetworkSettings(nil)
        if detached.pump != nil || detached.routing != nil {
            let drainBox = UncheckedSendableBox(value: detached)
            let gate = StopCompletionGate()
            await withCheckedContinuation { continuation in
                gate.install(continuation)
                DispatchQueue.global(qos: .userInitiated).async {
                    drainBox.value.pump?.stop()
                    drainBox.value.routing?.stop()
                    gate.finish()
                }
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 2.0) {
                    gate.finish()
                }
            }
        }
        lifecycle.finishStop()
        #if os(iOS) && canImport(WidgetKit)
        if let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: TunnelIdentifiers.appGroup) {
            let existing = VeluneWidgetStore.load(in: container)
            VeluneWidgetStore.save(
                VeluneWidgetSnapshot(
                    phase: "disconnected",
                    profileName: existing?.profileName,
                    mode: existing?.mode,
                    primaryGroup: existing?.primaryGroup,
                    primaryNode: existing?.primaryNode
                ),
                in: container
            )
            WidgetCenter.shared.reloadAllTimelines()
        }
        #endif
    }

    /// 清理上一次扩展异常终止可能遗留在 App Group runtime/ 下的孤儿暂存目录，防止磁盘持续堆积。
    private static func cleanupStaleRuntimeWorkspaces(in container: URL) {
        let runtimeRoot = container.appendingPathComponent("runtime", isDirectory: true)
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: runtimeRoot,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else { return }
        for entry in entries {
            let name = entry.lastPathComponent
            if name.hasPrefix("geo-runtime-") || name.hasPrefix("geo-session-") {
                try? FileManager.default.removeItem(at: entry)
            }
        }
    }

    override func sleep(completionHandler: @escaping () -> Void) {
        // 锁屏与后台 Dark Wake 期间不拆隧道、不销毁任何运行缓存，仅记录入睡时间供唤醒后判定是否淘汰半开 DoH 连接。
        monitorLock.withLock {
            lastSleepUptime = ProcessInfo.processInfo.systemUptime
        }
        recordActiveJournalEvent("sleep")
        completionHandler()
    }

    override func wake() {
        // 物理网卡变化、路径曾中断或休眠超过 15 秒时刷新出口与 DNS 连接池，避免蜂窝 NAT 休眠后的半开 DoH 连接挂死。
        guard let runtime = lifecycle.activeRuntime() else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let detected = currentPhysicalInterfaceName()
        let (ifaceToRefresh, detail): (String?, String?) = monitorLock.withLock {
            let sleepDuration = lastSleepUptime > 0 ? max(0, now - lastSleepUptime) : 0
            lastSleepUptime = 0
            let chosen = detected ?? currentOutboundInterface
            let changed = (detected != nil && detected != currentOutboundInterface)
            let recovered = !lastPathSatisfied
            let longSleep = sleepDuration >= 15.0
            let shouldRefresh = changed || recovered || longSleep
            if let detected {
                currentOutboundInterface = detected
                lastPathSatisfied = true
            }
            let message = chosen.map {
                "iface=\($0) refresh=\(shouldRefresh ? 1 : 0) sleepDur=\(Int(sleepDuration))s"
            }
            return (shouldRefresh ? chosen : nil, message)
        }
        recordActiveJournalEvent("wake", detail: detail)
        if let ifaceToRefresh {
            runtime.updateOutboundInterface(ifaceToRefresh)
        }
    }

    private func startHeartbeatTimer() {
        stopHeartbeatTimer()
        let queue = DispatchQueue(label: "dev.velune.heartbeat", qos: .utility)
        let timer = DispatchSource.makeTimerSource(queue: queue)
        // 启动初期第 10s、30s 快速采集，随后每 60s 心跳一次，低开销持续留下内存曲线证据。
        timer.schedule(deadline: .now() + 10.0, repeating: 10.0, leeway: .seconds(2))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            let (container, pump, shouldRecord, tick) = self.monitorLock.withLock { () -> (URL?, PacketPump?, Bool, Int) in
                self.heartbeatTickCount += 1
                let count = self.heartbeatTickCount
                let elapsed = self.sessionStartUptime > 0 ? ProcessInfo.processInfo.systemUptime - self.sessionStartUptime : 0
                let periodic = count == 1 || count == 3 || (elapsed >= 60 && count % 6 == 0)
                return (self.activeContainer, self.activePump, periodic, count)
            }
            guard let container, let runtime = self.lifecycle.activeRuntime() else { return }
            let currentPhys = TunnelLifecycle.currentMemoryFootprintBytes() ?? 0
            let jumped = self.monitorLock.withLock { () -> Bool in
                guard currentPhys > 0 else { return false }
                let delta = currentPhys > self.lastHeartbeatPhysBytes ? currentPhys - self.lastHeartbeatPhysBytes : 0
                if shouldRecord || delta >= 3 * 1_048_576 {
                    self.lastHeartbeatPhysBytes = currentPhys
                    return true
                }
                return false
            }
            if jumped {
                var hbDetail = "tick=\(tick) v6=\(runtime.ipv6Enabled ? 1 : 0)"
                if let netDiag = runtime.networkDiagnosticSummary() {
                    hbDetail += " " + netDiag
                }
                self.recordJournalEvent("heartbeat", detail: hbDetail, in: container, runtime: runtime, pump: pump, precomputedPhys: currentPhys)
            }
            let goroutines = runtime.memoryStats()?.goroutines ?? 0
            if goroutines >= 400 {
                let now = ProcessInfo.processInfo.systemUptime
                let shouldProfile = self.monitorLock.withLock { () -> Bool in
                    guard now - self.lastGoroutineSpikeUptime >= 10.0 else { return false }
                    self.lastGoroutineSpikeUptime = now
                    return true
                }
                if shouldProfile, let summary = runtime.goroutineSummary() {
                    self.recordJournalEvent("gr_spike", detail: summary, in: container, runtime: runtime, pump: pump, precomputedPhys: currentPhys)
                }
            }
        }
        monitorLock.withLock { heartbeatTimer = timer }
        timer.resume()
    }

    private func stopHeartbeatTimer() {
        let existing = monitorLock.withLock { () -> DispatchSourceTimer? in
            let current = heartbeatTimer
            heartbeatTimer = nil
            return current
        }
        existing?.cancel()
    }

    private func startMemoryPressureMonitoring() {
        stopMemoryPressureMonitoring()
        let queue = DispatchQueue(label: "dev.velune.memory-pressure", qos: .utility)
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: queue)
        source.setEventHandler { [weak self, weak source] in
            guard let self, let source else { return }
            let now = ProcessInfo.processInfo.systemUptime
            let (shouldTrim, container, pump) = self.monitorLock.withLock { () -> (Bool, URL?, PacketPump?) in
                guard now - self.lastMemoryTrimUptime >= 10.0 else { return (false, nil, nil) }
                self.lastMemoryTrimUptime = now
                return (true, self.activeContainer, self.activePump)
            }
            guard shouldTrim else { return }
            let level = source.data.contains(.critical) ? "critical" : "warning"
            let before = TunnelLifecycle.currentMemoryFootprintBytes() ?? 0
            // 统一仅做温和内存裁剪与缓存释放，避免压力抖动期间强行重置 DNS 连接。
            VeluneTrimMemory(0)
            let after = TunnelLifecycle.currentMemoryFootprintBytes() ?? 0
            if let container {
                let detail = String(format: "level=%@ before=%.1fM after=%.1fM", level, Double(before) / 1_048_576.0, Double(after) / 1_048_576.0)
                let activeRuntime = self.lifecycle.activeRuntime()
                self.recordJournalEvent("mem_pressure", detail: detail, in: container, runtime: activeRuntime, pump: pump, precomputedPhys: after)
                if let activeRuntime, let summary = activeRuntime.goroutineSummary() {
                    self.recordJournalEvent("gr_spike", detail: summary, in: container, runtime: activeRuntime, pump: pump, precomputedPhys: after)
                }
            }
        }
        monitorLock.withLock { memoryPressureSource = source }
        source.resume()
    }

    private func stopMemoryPressureMonitoring() {
        let existing = monitorLock.withLock { () -> DispatchSourceMemoryPressure? in
            let current = memoryPressureSource
            memoryPressureSource = nil
            return current
        }
        existing?.cancel()
    }

    private func startPersistentPathMonitor(initialInterface: String) {
        stopPersistentPathMonitor()
        // 排除 .other（utun 本身）和 .loopback，仅监听真实物理出口变化。
        let monitor = NWPathMonitor(prohibitedInterfaceTypes: [.other, .loopback])
        monitorLock.withLock {
            currentOutboundInterface = initialInterface
            lastPathSatisfied = true
            pathMonitor = monitor
        }
        monitor.pathUpdateHandler = { [weak self] path in
            self?.handlePhysicalPathUpdate(path)
        }
        monitor.start(queue: DispatchQueue(label: "dev.velune.path-monitor"))
    }

    private func handlePhysicalPathUpdate(_ path: Network.NWPath) {
        guard path.status == .satisfied else {
            let changed = monitorLock.withLock { () -> Bool in
                let wasSatisfied = lastPathSatisfied
                lastPathSatisfied = false
                return wasSatisfied
            }
            if changed {
                recordActiveJournalEvent("path_change", detail: "state=unsatisfied")
            }
            return
        }
        guard let physical = path.availableInterfaces.first(where: {
            ($0.type == .wifi || $0.type == .cellular || $0.type == .wiredEthernet) && path.usesInterfaceType($0.type)
        }) else { return }
        let shouldRefresh = monitorLock.withLock { () -> Bool in
            let interfaceChanged = currentOutboundInterface != physical.name
            let recovered = !lastPathSatisfied
            currentOutboundInterface = physical.name
            lastPathSatisfied = true
            return interfaceChanged || recovered
        }
        if shouldRefresh {
            let kind = Self.interfaceTypeName(physical.type)
            recordActiveJournalEvent("path_change", detail: "iface=\(kind)")
            lifecycle.activeRuntime()?.updateOutboundInterface(physical.name)
        }
    }

    private func stopPersistentPathMonitor() {
        let existing = monitorLock.withLock { () -> NWPathMonitor? in
            let current = pathMonitor
            pathMonitor = nil
            currentOutboundInterface = nil
            lastPathSatisfied = true
            return current
        }
        existing?.cancel()
    }

    private func currentPhysicalInterfaceName() -> String? {
        guard let path = monitorLock.withLock({ pathMonitor?.currentPath }), path.status == .satisfied else { return nil }
        return path.availableInterfaces.first {
            ($0.type == .wifi || $0.type == .cellular || $0.type == .wiredEthernet) && path.usesInterfaceType($0.type)
        }?.name
    }

    private func recordActiveJournalEvent(_ event: String, detail: String? = nil) {
        let (container, pump) = monitorLock.withLock { (activeContainer, activePump) }
        guard let container else { return }
        recordJournalEvent(event, detail: detail, in: container, runtime: lifecycle.activeRuntime(), pump: pump)
    }

    private func recordJournalEvent(
        _ event: String,
        detail: String? = nil,
        in container: URL,
        runtime: PacketRuntime? = nil,
        pump: PacketPump? = nil,
        precomputedPhys: UInt64? = nil
    ) {
        let phys = precomputedPhys ?? TunnelLifecycle.currentMemoryFootprintBytes()
        let mem = runtime?.memoryStats()
        let pumpStats = pump?.stats()
        let start = monitorLock.withLock { sessionStartUptime }
        let uptime = start > 0 ? Int64(max(0, ProcessInfo.processInfo.systemUptime - start)) : nil
        let entry = TunnelLifecycleEvent(
            source: "ext",
            event: event,
            detail: detail,
            physBytes: phys,
            goAllocBytes: mem?.heapAllocBytes,
            goInuseBytes: mem?.heapInuseBytes,
            goUnreleasedBytes: mem?.heapUnreleasedBytes,
            goroutines: mem?.goroutines,
            activeConnections: mem?.activeConnections,
            uptimeSec: uptime,
            writeFailures: pumpStats?.writeFailures,
            pushDrops: pumpStats?.pushDrops
        )
        TunnelLifecycleJournal.append(entry, in: container)
    }

    private static func interfaceTypeName(_ type: NWInterface.InterfaceType) -> String {
        switch type {
        case .wifi: "wifi"
        case .cellular: "cellular"
        case .wiredEthernet: "wired"
        default: "other"
        }
    }

    private static func stopReasonName(_ reason: NEProviderStopReason) -> String {
        let label: String
        switch reason {
        case .none: label = "none"
        case .userInitiated: label = "userInitiated"
        case .providerFailed: label = "providerFailed"
        case .noNetworkAvailable: label = "noNetworkAvailable"
        case .unrecoverableNetworkChange: label = "unrecoverableNetworkChange"
        case .providerDisabled: label = "providerDisabled"
        case .authenticationCanceled: label = "authenticationCanceled"
        case .configurationFailed: label = "configurationFailed"
        case .idleTimeout: label = "idleTimeout"
        case .configurationDisabled: label = "configurationDisabled"
        case .configurationRemoved: label = "configurationRemoved"
        case .superceded: label = "superceded"
        case .userLogout: label = "userLogout"
        case .userSwitch: label = "userSwitch"
        case .connectionFailed: label = "connectionFailed"
        case .sleep: label = "sleep"
        case .appUpdate: label = "appUpdate"
        case .internalError: label = "internalError"
        @unknown default: label = "unknown"
        }
        return "\(label)(\(reason.rawValue))"
    }

    override func handleAppMessage(_ messageData: Data, completionHandler: ((Data?) -> Void)? = nil) {
        controls.handle(messageData, completion: completionHandler)
    }

    private func physicalInterface() async throws -> (String, String) {
        let monitor = NWPathMonitor(prohibitedInterfaceTypes: [.other, .loopback])
        let once = PathCompletionGate()
        return try await withCheckedThrowingContinuation { continuation in
            monitor.pathUpdateHandler = { path in
                guard path.status == .satisfied else { return }
                let physical = path.availableInterfaces.first {
                    ($0.type == .wifi || $0.type == .cellular || $0.type == .wiredEthernet) && path.usesInterfaceType($0.type)
                }
                guard let physical, once.claim() else { return }
                monitor.cancel()
                let kind = Self.interfaceTypeName(physical.type)
                continuation.resume(returning: (physical.name, kind))
            }
            let queue = DispatchQueue(label: "dev.velune.initial-path")
            monitor.start(queue: queue)
            queue.asyncAfter(deadline: .now() + 10) {
                guard once.claim() else { return }
                monitor.cancel()
                continuation.resume(throwing: TunnelSetupError.noPhysicalInterface)
            }
        }
    }
}

private final class PathCompletionGate: @unchecked Sendable {
    private let lock = NSLock()
    private var completed = false
    func claim() -> Bool {
        lock.withLock {
            guard !completed else { return false }
            completed = true
            return true
        }
    }
}
