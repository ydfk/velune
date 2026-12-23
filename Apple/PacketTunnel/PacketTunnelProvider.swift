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

final class PacketTunnelProvider: NEPacketTunnelProvider, @unchecked Sendable {
    private let lifecycle: TunnelLifecycle
    private let controls: ProviderControlService
    private let monitorLock = NSLock()
    private var pathMonitor: NWPathMonitor?
    private var currentOutboundInterface: String?
    private var lastPathSatisfied = true
    private var lastPathSignature: String?
    private var memoryPressureSource: DispatchSourceMemoryPressure?
    private var lastMemoryTrimUptime: TimeInterval = 0

    override init() {
        let lifecycle = TunnelLifecycle()
        self.lifecycle = lifecycle
        controls = ProviderControlService(lifecycle: lifecycle)
        super.init()
    }

    nonisolated(nonsending) override func startTunnel(options: [String: NSObject]? = nil) async throws {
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
        let attemptID = (options?["attemptID"] as? String).flatMap(UUID.init(uuidString:))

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

            let requestedProfile = (options?["profileID"] as? String).flatMap(UUID.init(uuidString:))
            let requestedRevision = (options?["revisionID"] as? String).flatMap(UUID.init(uuidString:))
            if options?["profileID"] != nil || options?["revisionID"] != nil {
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

            currentAttemptStage = .snapshotRead
            activeStageStart = monotonicMs()
            traceRevision = requestedRevision
            record(.snapshot)

            // 使用局部作用域读取快照并提前计算 SHA-256 摘要，避免启动期 Swift 侧长期持有大份 YAML。
            let loadedSnapshot: (identity: TunnelIdentity, preparation: RoutingPreparationIdentity?, resources: [SnapshotResourceLocation], yaml: Data) = try {
                let snapshot: SnapshotConfiguration
                if let requestedRevision {
                    snapshot = try SnapshotReader.configuration(for: requestedRevision, in: container)
                    guard snapshot.profileID == requestedProfile, snapshot.revisionID == requestedRevision else {
                        throw TunnelSetupError.missingConfiguration
                    }
                } else {
                    snapshot = try SnapshotReader.lastKnownGoodConfiguration(in: container)
                    traceRevision = snapshot.revisionID
                }
                let identity = TunnelIdentity(profileID: snapshot.profileID, revisionID: snapshot.revisionID)
                let preparation = snapshot.sourceRevisionID.map { RoutingPreparationIdentity(sourceRevisionID: $0, yaml: snapshot.yaml) }
                return (identity, preparation, snapshot.runtimeResources, snapshot.yaml)
            }()
            let identity = loadedSnapshot.identity
            let preparation = loadedSnapshot.preparation
            let resourceLocations = loadedSnapshot.resources
            stagedResourceCount = resourceLocations.count
            stagedResourceBytes = resourceLocations.reduce(0) { $0 + $1.byteCount }
            closeCurrentStage(succeeded: true)

            currentAttemptStage = .interfaceWait
            record(.interface)
            let (interface, kind) = try await physicalInterface()
            detectedInterfaceType = kind
            closeCurrentStage(succeeded: true, detailCode: kind)

            currentAttemptStage = .runtimeStage
            record(.runtime)
            var currentStep = TunnelStartupTrace.Stage.runtime
            let runtime: PacketRuntime
            do {
                var yamlPayload: Data? = loadedSnapshot.yaml
                let content = yamlPayload!
                yamlPayload = nil
                runtime = try PacketRuntime(
                    configuration: content,
                    directory: container.appendingPathComponent("runtime", isDirectory: true),
                    outboundInterface: interface, resourceLocations: resourceLocations
                ) { stage in
                    if stage != currentStep {
                        closeCurrentStage(succeeded: true)
                    }
                    currentStep = stage
                    currentAttemptStage = stage.attemptStage
                    record(stage)
                }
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
            settings.ipv4Settings = ipv4
            let ipv6 = NEIPv6Settings(addresses: ["fdfe:dcba:9877::1"], networkPrefixLengths: [126])
            ipv6.includedRoutes = [NEIPv6Route.default()]
            settings.ipv6Settings = ipv6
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
            let created = PacketPump(flow: packetFlow, runtime: runtime) { [weak self] in
                self?.lifecycle.markUnhealthy()
                self?.cancelTunnelWithError(PacketRuntimeError.stopped)
            }
            guard lifecycle.activate(created, token: token) else { throw CancellationError() }
            created.start()
            startMemoryPressureMonitoring()
            startPersistentPathMonitor(initialInterface: interface)
            closeCurrentStage(succeeded: true)
            record(.ready)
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
            WidgetCenter.shared.reloadAllTimelines()
            #endif
        } catch {
            stopMemoryPressureMonitoring()
            stopPersistentPathMonitor()
            if let pendingRouting { pendingRouting.stop() } else { pendingRuntime?.stop() }
            try? await setTunnelNetworkSettings(nil)
            lifecycle.finishFailedStart(token: token)
            throw error
        }
    }

    nonisolated(nonsending) override func stopTunnel(with reason: NEProviderStopReason) async {
        stopMemoryPressureMonitoring()
        stopPersistentPathMonitor()
        lifecycle.beginStop()
        try? await setTunnelNetworkSettings(nil)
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

    override func sleep(completionHandler: @escaping () -> Void) {
        // 切后台/锁屏时不拆隧道，在带 1 秒超时闸门的工作队列中完成内存归还，确保 completionHandler 仅调用一次。
        let gate = SleepCompletionGate(completionHandler)
        let queue = DispatchQueue(label: "dev.velune.sleep-trim", qos: .utility)
        queue.asyncAfter(deadline: .now() + 1.0) {
            gate.complete()
        }
        queue.async {
            VeluneTrimMemory(0)
            gate.complete()
        }
    }

    override func wake() {
        // 唤醒后强制刷新物理网卡与 DNS 连接缓存，即使接口名未变化也清空失效路由。
        if let runtime = lifecycle.activeRuntime() {
            let iface = currentPhysicalInterfaceName() ?? monitorLock.withLock { currentOutboundInterface }
            if let iface {
                monitorLock.withLock { currentOutboundInterface = iface }
                runtime.updateOutboundInterface(iface)
            }
            runtime.setSuspended(false)
        }
    }

    private func startMemoryPressureMonitoring() {
        stopMemoryPressureMonitoring()
        let queue = DispatchQueue(label: "dev.velune.memory-pressure", qos: .utility)
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: queue)
        source.setEventHandler { [weak self, weak source] in
            guard let self, let source else { return }
            let now = ProcessInfo.processInfo.systemUptime
            let shouldTrim = self.monitorLock.withLock { () -> Bool in
                guard now - self.lastMemoryTrimUptime >= 5.0 else { return false }
                self.lastMemoryTrimUptime = now
                return true
            }
            guard shouldTrim else { return }
            let aggressive = source.data.contains(.critical) ? Int32(1) : Int32(0)
            VeluneTrimMemory(aggressive)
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
            lastPathSignature = nil
            pathMonitor = monitor
        }
        monitor.pathUpdateHandler = { [weak self] path in
            self?.handlePhysicalPathUpdate(path)
        }
        monitor.start(queue: DispatchQueue(label: "dev.velune.path-monitor"))
    }

    private func handlePhysicalPathUpdate(_ path: Network.NWPath) {
        guard path.status == .satisfied else {
            monitorLock.withLock { lastPathSatisfied = false }
            return
        }
        guard let physical = path.availableInterfaces.first(where: {
            ($0.type == .wifi || $0.type == .cellular || $0.type == .wiredEthernet) && path.usesInterfaceType($0.type)
        }) else { return }
        let gateways = path.gateways.map(\.debugDescription).sorted().joined(separator: ",")
        let signature = "\(physical.name)|exp=\(path.isExpensive)|con=\(path.isConstrained)|v4=\(path.supportsIPv4)|v6=\(path.supportsIPv6)|gw=\(gateways)"
        let shouldRefresh = monitorLock.withLock { () -> Bool in
            let interfaceChanged = currentOutboundInterface != physical.name
            let recovered = !lastPathSatisfied
            let signatureChanged = lastPathSignature != nil && lastPathSignature != signature
            currentOutboundInterface = physical.name
            lastPathSatisfied = true
            lastPathSignature = signature
            return interfaceChanged || recovered || signatureChanged
        }
        if shouldRefresh {
            lifecycle.activeRuntime()?.updateOutboundInterface(physical.name)
        }
    }

    private func stopPersistentPathMonitor() {
        let existing = monitorLock.withLock { () -> NWPathMonitor? in
            let current = pathMonitor
            pathMonitor = nil
            currentOutboundInterface = nil
            lastPathSatisfied = true
            lastPathSignature = nil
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
                let kind: String
                switch physical.type {
                case .wifi: kind = "wifi"
                case .cellular: kind = "cellular"
                case .wiredEthernet: kind = "wired"
                default: kind = "other"
                }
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

private final class SleepCompletionGate: @unchecked Sendable {
    private let lock = NSLock()
    private var handler: (() -> Void)?

    init(_ handler: @escaping () -> Void) {
        self.handler = handler
    }

    func complete() {
        let callback = lock.withLock { () -> (() -> Void)? in
            let current = handler
            handler = nil
            return current
        }
        callback?()
    }
}
