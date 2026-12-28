#if os(macOS)
import Foundation
import Observation
import ServiceManagement
import SystemConfiguration

enum MacAccessMode: String, CaseIterable {
    case system = "系统代理"
    case tunnel = "TUN"

    var runtimeTarget: RuntimeTarget {
        switch self {
        case .system: return .macLocalProxy
        case .tunnel: return .appleTunnel
        }
    }
}

private final class DataReplyGate: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<(Data?, NSError?), Never>?

    init(_ value: CheckedContinuation<(Data?, NSError?), Never>) { continuation = value }
    func finish(_ data: Data?, error: NSError? = nil) {
        let target = lock.withLock {
            let current = continuation
            continuation = nil
            return current
        }
        target?.resume(returning: (data, error))
    }
}

@MainActor @Observable final class MacProxyDriver: TunnelDriving, CoreControlling {
    let tunDriver = MacTunDriver()
    private let service = SMAppService.agent(plistName: "dev.velune.proxy.plist")
    private var connection: NSXPCConnection?
    private var routing: DeviceRoutingRuntime?
    private var session: ProviderReport?
    private var generation = UUID()
    private var networkStore: SCDynamicStore?
    private var timingsByAttempt: [UUID: [StageTiming]] = [:]
    private var pendingApprovalAttemptID: UUID?
    private(set) var issue: ProxyResult?
    private(set) var detail: TunnelFailureDetail?
    private(set) var port: Int?
    private(set) var networkChangedNotice: String?
    private(set) var pendingRecoveryLease: ProxyInspectionReport?
    var onNetworkReset: (@MainActor () async -> Void)? {
        didSet {
            tunDriver.onUnexpectedDisconnect = onNetworkReset
        }
    }

    /// 检查当前应用包内是否嵌入了特权 TUN 守护进程；统一版 macOS 同时支持系统代理与原生 utun TUN。
    static var isTunDaemonEmbedded: Bool {
        MacTunDriver.isEmbedded
    }

    var mode: MacAccessMode = {
        guard MacProxyDriver.isTunDaemonEmbedded else { return .system }
        return UserDefaults.standard.bool(forKey: "velune.useTunnel") ? .tunnel : .system
    }() {
        didSet {
            if !Self.isTunDaemonEmbedded && mode == .tunnel {
                mode = .system
                return
            }
            UserDefaults.standard.set(mode == .tunnel, forKey: "velune.useTunnel")
            issue = nil
            detail = nil
            networkChangedNotice = nil
        }
    }

    var tunOptions = TunStartOptions()

    var activeTunDeviceName: String? {
        mode == .tunnel ? tunDriver.activeDeviceName : nil
    }

    var activeMixedPort: Int? {
        mode == .tunnel ? tunDriver.activeMixedPort : port
    }

    var configuredPort: Int = {
        if UserDefaults.standard.object(forKey: "velune.mac.mixedPort") == nil { return 7890 }
        let stored = UserDefaults.standard.integer(forKey: "velune.mac.mixedPort")
        return (stored == 0 || (1024...65535).contains(stored)) ? stored : 7890
    }() {
        didSet { UserDefaults.standard.set(configuredPort, forKey: "velune.mac.mixedPort") }
    }

    var allowLAN: Bool = UserDefaults.standard.bool(forKey: "velune.mac.allowLAN") {
        didSet { UserDefaults.standard.set(allowLAN, forKey: "velune.mac.allowLAN") }
    }

    var useProxyBypass: Bool = true
    var proxyBypassDomains: [String] = []

    func applyPortSettings(port: Int, allowLAN: Bool) {
        let clamped = (port == 0 || (1024...65535).contains(port)) ? port : 7890
        self.configuredPort = clamped
        self.allowLAN = allowLAN
    }

    var targetKind: ConnectionTarget {
        mode == .tunnel ? .macTunnel : .macSystemProxy
    }

    var lastFailureDetail: TunnelFailureDetail? {
        mode == .tunnel ? tunDriver.lastFailureDetail : detail
    }

    func attemptStageTimings(for attemptID: UUID) -> [StageTiming] {
        mode == .tunnel ? tunDriver.attemptStageTimings(for: attemptID) : (timingsByAttempt[attemptID] ?? [])
    }

    func lastReportedStage(for identity: TunnelIdentity, attemptID: UUID?) -> AttemptStage? {
        mode == .tunnel ? tunDriver.lastReportedStage(for: identity, attemptID: attemptID) : detail?.stage
    }

    func currentStatus() async throws -> SystemTunnelStatus {
        if mode == .tunnel { return tunDriver.currentStatus() }
        return session == nil ? .disconnected : .connected
    }

    /// 应用启动时执行的只读检查：绝不弹授权、不改系统代理、不调用 VPN API。
    func inspectStartupState() async {
        guard mode == .system, service.status == .enabled else {
            pendingRecoveryLease = nil
            return
        }
        let outcome = await inspectViaTransientXPC()
        guard let report = outcome.report, report.pendingLeasePort != nil else {
            pendingRecoveryLease = nil
            return
        }
        pendingRecoveryLease = report
    }

    /// 检查从系统设置返回后，原待批准请求是否已可自动继续一次。
    func consumeApprovedRetryFlag() -> Bool {
        if mode == .tunnel {
            return tunDriver.consumeApprovedRetryFlag()
        }
        guard pendingApprovalAttemptID != nil, service.status == .enabled else { return false }
        pendingApprovalAttemptID = nil
        return true
    }

    func clearPendingApprovalRetry() {
        pendingApprovalAttemptID = nil
        tunDriver.clearPendingApprovalRetry()
    }

    /// 用户点击「恢复系统代理」时显式恢复上次遗留的租约。
    func recoverPendingLease() async -> Bool {
        let port = pendingRecoveryLease?.pendingLeasePort ?? 0
        guard let link = makeConnection() else {
            _ = record(.agentUnavailable, stage: .disconnectRestore)
            return false
        }
        link.resume()
        let reply = await sendRestore(link, expectedPort: port)
        link.invalidate()
        guard reply.proxyResult == .ok else {
            _ = record(.restoreFailed, stage: .disconnectRestore, scErrorCode: reply.scErrorCode, osStatus: reply.osStatus, detailCode: reply.stage)
            return false
        }
        pendingRecoveryLease = nil
        issue = nil
        detail = nil
        return true
    }

    private var isRunningFromApplications: Bool {
        let bundlePath = Bundle.main.bundleURL.standardizedFileURL.path
        let systemApps = "/Applications/"
        let userApps = (NSHomeDirectory() as NSString).appendingPathComponent("Applications") + "/"
        return bundlePath.hasPrefix(systemApps) || bundlePath.hasPrefix(userApps)
    }

    private static func smStatusCode(_ status: SMAppService.Status) -> String {
        switch status {
        case .notRegistered: return "notRegistered"
        case .enabled: return "enabled"
        case .requiresApproval: return "requiresApproval"
        case .notFound: return "notFound"
        @unknown default: return "unknown"
        }
    }

    private func registerAgentIfNeeded() async throws {
        if service.status == .requiresApproval {
            throw record(.approvalRequired, stage: .authorization, detailCode: "sm_requiresApproval")
        }
        var lastError: NSError?
        if service.status != .enabled {
            do {
                try service.register()
            } catch {
                lastError = error as NSError
            }
            if service.status == .notFound || (service.status != .enabled && service.status != .requiresApproval) {
                try? await service.unregister()
                do {
                    try service.register()
                    lastError = nil
                } catch {
                    lastError = error as NSError
                }
            }
            try? await Task.sleep(for: .milliseconds(150))
        }
        let status = service.status
        guard status == .enabled else {
            let statusName = Self.smStatusCode(status)
            if status == .requiresApproval {
                throw record(.approvalRequired, stage: .authorization, errorDomain: lastError?.domain,
                             errorCode: lastError?.code, detailCode: "sm_requiresApproval")
            }
            if !isRunningFromApplications {
                throw record(.agentUnavailable, stage: .authorization, errorDomain: lastError?.domain,
                             errorCode: lastError?.code, detailCode: "notInApplications_\(statusName)",
                             customMessage: "当前应用未从「应用程序」启动（macOS 后台代理助手要求安装到 /Applications）。请将新版 Velune.app 覆盖到「应用程序」后重新启动，或先切换为 TUN 模式。")
            }
            throw record(.agentUnavailable, stage: .authorization, errorDomain: lastError?.domain,
                         errorCode: lastError?.code, detailCode: "register_\(statusName)",
                         customMessage: "代理助手未启用（状态：\(statusName)）。请在「系统设置 → 通用 → 登录项与扩展」开启微澜后台权限，或退出旧版后从「应用程序」重新启动新版。")
        }
    }

    func configure() async throws {
        issue = nil
        detail = nil
        networkChangedNotice = nil
        if mode == .tunnel { return try await tunDriver.configure() }

        try await registerAgentIfNeeded()

        // 验证 XPC 连通性；若刚更新版本导致旧 launchd 句柄失效或协议不匹配，尝试一次刷新重注册。
        var outcome = await inspectViaTransientXPC()
        if outcome.report == nil {
            try? await service.unregister()
            do {
                try service.register()
                try? await Task.sleep(for: .milliseconds(200))
                outcome = await inspectViaTransientXPC()
            } catch {
                outcome = (nil, error as NSError)
            }
        }
        if let inspection = outcome.report {
            if !inspection.hasPrimaryService {
                throw record(.noNetwork, stage: .preflightConflict)
            }
            if inspection.hasConflict {
                throw record(.conflict, stage: .preflightConflict, detailCode: inspection.conflictKinds.joined(separator: "-"))
            }
            return
        }
        let statusName = Self.smStatusCode(service.status)
        if service.status == .requiresApproval {
            throw record(.approvalRequired, stage: .authorization, detailCode: "sm_requiresApproval")
        }
        let err = outcome.error
        let suffix = err.map { "（\($0.domain) \($0.code)）" } ?? ""
        throw record(
            .agentUnavailable,
            stage: .authorization,
            errorDomain: err?.domain,
            errorCode: err?.code,
            detailCode: "xpcInspect_\(statusName)",
            customMessage: "无法与代理助手通信\(suffix)。若刚更新版本，请退出旧版并把新版 Velune.app 覆盖到「应用程序」后启动，再到「登录项与扩展」重新开启微澜后台权限。"
        )
    }

    func start(_ identity: TunnelIdentity) async throws {
        try await start(identity, attemptID: UUID())
    }

    func start(_ identity: TunnelIdentity, attemptID: UUID) async throws {
        if mode == .tunnel { return try await tunDriver.start(identity, attemptID: attemptID, options: tunOptions) }
        timingsByAttempt[attemptID] = []
        let attempt = UUID()
        generation = attempt
        guard let root = TunnelIdentifiers.macRuntimeContainerURL()
        else { throw record(.coreFailed, stage: .coreStart, detailCode: "appGroupMissing") }

        let coreBegin = monotonicMs()
        let requestedPort = configuredPort
        let allowLANFlag = allowLAN
        let prepared: (DeviceRoutingRuntime, Int)
        do {
            prepared = try await Task.detached(priority: .userInitiated) {
                let snapshot = try SnapshotReader.configuration(for: identity.revisionID, in: root)
                guard snapshot.revisionID == identity.revisionID, snapshot.profileID == identity.profileID else {
                    throw TunnelControlError.providerMismatch
                }
                let runtime = try PacketRuntime(
                    configuration: snapshot.yaml,
                    directory: root.appendingPathComponent("local-proxy", isDirectory: true),
                    outboundInterface: "",
                    resourceLocations: snapshot.runtimeResources,
                    localProxy: true,
                    requestedProxyPort: requestedPort,
                    allowLAN: allowLANFlag
                )
                guard runtime.proxyPort > 0 else { runtime.stop(); throw ProxyResult.coreFailed }
                let preparation = snapshot.sourceRevisionID.map {
                    RoutingPreparationIdentity(sourceRevisionID: $0, yaml: snapshot.yaml)
                }
                let active = DeviceRoutingRuntime(
                    core: runtime,
                    store: DeviceRoutingStore(container: root),
                    profileID: snapshot.profileID,
                    preparation: preparation
                )
                return (active, runtime.proxyPort)
            }.value
        } catch let PacketRuntimeError.portInUse(busyPort) {
            appendTiming(attemptID, .coreStart, start: coreBegin, succeeded: false, detailCode: "portInUse")
            throw record(
                .coreFailed,
                stage: .coreStart,
                detailCode: "portInUse",
                customMessage: "本地代理端口 \(busyPort) 已被其他程序占用，请前往「设置」修改端口后重试。"
            )
        } catch {
            appendTiming(attemptID, .coreStart, start: coreBegin, succeeded: false, detailCode: "coreStartFailed")
            throw record(.coreFailed, stage: .coreStart)
        }
        appendTiming(attemptID, .coreStart, start: coreBegin, succeeded: true)

        let (runtime, number) = prepared
        guard generation == attempt else {
            await Task.detached { runtime.stop() }.value
            throw CancellationError()
        }
        routing = runtime

        // 先真实探测回环监听可接受 HTTP/CONNECT 代理请求，再改动系统代理设置。
        let probeBegin = monotonicMs()
        let probeOK = await Self.probeLocalProxy(port: number)
        appendTiming(attemptID, .localProxyProbe, start: probeBegin, succeeded: probeOK, detailCode: probeOK ? "ok" : "probeFailed")
        guard probeOK else {
            await shutDown()
            throw record(.coreFailed, stage: .localProxyProbe, detailCode: "probeFailed")
        }

        guard let link = makeConnection() else {
            await shutDown()
            throw record(.agentUnavailable, stage: .systemApply)
        }
        link.invalidationHandler = { [weak self] in
            Task { @MainActor in await self?.agentLost(attempt) }
        }
        link.interruptionHandler = { [weak self] in
            Task { @MainActor in await self?.agentLost(attempt) }
        }
        connection = link
        link.resume()

        let applyBegin = monotonicMs()
        let reply = await sendApply(link, port: number, attemptID: attemptID.uuidString)
        guard generation == attempt else { throw issue ?? .agentUnavailable }
        let result = reply.proxyResult
        appendTiming(
            attemptID, .systemApply, start: applyBegin, succeeded: result == .ok,
            errorDomain: reply.scErrorCode != nil ? "SCError" : (reply.osStatus != nil ? "OSStatus" : nil),
            errorCode: reply.scErrorCode.map(Int.init) ?? reply.osStatus.map(Int.init),
            detailCode: reply.stage
        )
        guard result == .ok else {
            await shutDown()
            throw record(result, stage: .systemApply, scErrorCode: reply.scErrorCode, osStatus: reply.osStatus, detailCode: reply.stage)
        }

        port = number
        pendingRecoveryLease = nil
        session = ProviderReport(phase: .running, sessionID: attempt, identity: identity, restoration: runtime.restoration)

        // 独立回读系统代理动态存储，确认两个代理字段均已生效。
        let readbackBegin = monotonicMs()
        for _ in 0..<20 {
            guard generation == attempt else { throw issue ?? .agentUnavailable }
            if isApplied(number) {
                appendTiming(attemptID, .readbackVerify, start: readbackBegin, succeeded: true)
                startNetworkServiceObserver(attempt: attempt)
                return
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        appendTiming(attemptID, .readbackVerify, start: readbackBegin, succeeded: false, detailCode: "readbackTimeout")
        throw record(.inactive, stage: .readbackVerify, detailCode: "readbackTimeout")
    }

    func stop() async {
        if mode == .tunnel { return await tunDriver.stop() }
        stopNetworkServiceObserver()
        if let activePort = port {
            let link = connection ?? makeConnection()
            if let link {
                if connection == nil { link.resume() }
                let reply = await sendRestore(link, expectedPort: activePort)
                if connection == nil { link.invalidate() }
                // 恢复失败时保持本地内核运行，绝不令用户断网或假报已断开。
                guard reply.proxyResult == .ok else {
                    _ = record(.restoreFailed, stage: .disconnectRestore, scErrorCode: reply.scErrorCode, osStatus: reply.osStatus, detailCode: reply.stage)
                    return
                }
                if issue == .restoreFailed { issue = nil; detail = nil }
            } else {
                _ = record(.restoreFailed, stage: .disconnectRestore, detailCode: "agentUnreachable")
                return
            }
        }
        await shutDown()
    }

    func report() async throws -> ProviderReport {
        if mode == .tunnel { return try await tunDriver.report() }
        guard let session else { throw TunnelControlError.providerUnreachable }
        guard let port, isApplied(port) else {
            if issue != .restoreFailed {
                _ = record(.inactive, stage: .readbackVerify, detailCode: "proxyClearedExternally")
            }
            throw TunnelControlError.providerUnreachable
        }
        if issue == .inactive { issue = nil; detail = nil }
        return session
    }

    func control(_ request: CoreControlRequest, session: ProviderReport) async throws -> CoreControlReply {
        if mode == .tunnel { return try await tunDriver.control(request, session: session) }
        guard let routing, self.session == session else { throw CoreControlFailure.notRunning }
        let reply = try await Task.detached { try routing.control(request) }.value
        guard self.session == session else { throw CoreControlFailure.notRunning }
        return reply
    }

    func showApproval(attemptID: UUID? = nil) {
        if mode == .tunnel {
            tunDriver.showApproval(attemptID: attemptID)
            return
        }
        pendingApprovalAttemptID = attemptID
        SMAppService.openSystemSettingsLoginItems()
    }

    // MARK: - 内部辅件

    private func record(
        _ failure: ProxyResult,
        stage: AttemptStage,
        errorDomain: String? = nil,
        errorCode: Int? = nil,
        scErrorCode: Int32? = nil,
        osStatus: Int32? = nil,
        detailCode: String? = nil,
        customMessage: String? = nil
    ) -> ProxyResult {
        issue = failure
        let domain = errorDomain ?? (scErrorCode != nil ? "SCError" : (osStatus != nil ? "OSStatus" : "VeluneProxy"))
        let code = errorCode ?? scErrorCode.map(Int.init) ?? osStatus.map(Int.init) ?? failure.rawValue
        let recovery: FailureRecoveryAction
        switch failure {
        case .approvalRequired, .agentUnavailable: recovery = .openLoginItemsSettings
        case .restoreFailed: recovery = .retryRestoreProxy
        case .conflict, .managedPolicyRestricted: recovery = .openNetworkSettings
        case .noNetwork, .inactive: recovery = .openNetworkSettings
        case .coreFailed: recovery = .retryResources
        default: recovery = .retryConnect
        }
        detail = TunnelFailureDetail(
            kind: failure.code,
            stage: stage,
            errorDomain: domain,
            errorCode: code,
            detailCode: detailCode ?? failure.code,
            recoveryAction: recovery,
            userMessage: customMessage ?? failure.message
        )
        return failure
    }

    private func appendTiming(_ attemptID: UUID, _ stage: AttemptStage, start: Int64, succeeded: Bool,
                              errorDomain: String? = nil, errorCode: Int? = nil, detailCode: String? = nil) {
        var list = timingsByAttempt[attemptID] ?? []
        list.append(StageTiming(stage: stage, startedAtMonotonicMs: start, endedAtMonotonicMs: monotonicMs(),
                                succeeded: succeeded, errorDomain: errorDomain, errorCode: errorCode, detailCode: detailCode))
        timingsByAttempt[attemptID] = list
    }

    private func monotonicMs() -> Int64 {
        Int64(ProcessInfo.processInfo.systemUptime * 1000)
    }

    private func isApplied(_ port: Int) -> Bool {
        guard let settings = SCDynamicStoreCopyProxies(nil) as? [String: Any] else { return false }
        return ProxyLease.isApplied(settings, port: port)
    }

    private func matchesAnyField(_ port: Int) -> Bool {
        guard let settings = SCDynamicStoreCopyProxies(nil) as? [String: Any] else { return false }
        return ProxyLease.matchesAnyField(settings, port: port)
    }

    private func makeConnection() -> NSXPCConnection? {
        let link = NSXPCConnection(machServiceName: ProxyIPC.name)
        link.remoteObjectInterface = NSXPCInterface(with: VeluneProxyIPC.self)
        link.setCodeSigningRequirement(ProxyIPC.requirement("dev.velune.proxy"))
        return link
    }

    private func inspectViaTransientXPC() async -> (report: ProxyInspectionReport?, error: NSError?) {
        guard let link = makeConnection() else {
            return (nil, NSError(domain: "VeluneProxy", code: -1, userInfo: nil))
        }
        link.resume()
        defer { link.invalidate() }
        let (data, xpcError) = await withCheckedContinuation { continuation in
            let gate = DataReplyGate(continuation)
            guard let remote = link.remoteObjectProxyWithErrorHandler({ error in gate.finish(nil, error: error as NSError) }) as? VeluneProxyIPC else {
                gate.finish(nil, error: NSError(domain: "VeluneProxy", code: -2, userInfo: nil))
                return
            }
            remote.inspect { gate.finish($0) }
            DispatchQueue.global().asyncAfter(deadline: .now() + 5) {
                gate.finish(nil, error: NSError(domain: "VeluneProxy", code: -3, userInfo: [NSLocalizedDescriptionKey: "timeout"]))
            }
        }
        guard let data else { return (nil, xpcError) }
        guard let report = try? JSONDecoder().decode(ProxyInspectionReport.self, from: data) else {
            return (nil, NSError(domain: "VeluneProxy", code: -4, userInfo: nil))
        }
        return (report, nil)
    }

    private func sendApply(_ link: NSXPCConnection, port: Int, attemptID: String) async -> ProxyOperationReply {
        let effectiveBypass = useProxyBypass ? proxyBypassDomains : []
        let (data, xpcError) = await withCheckedContinuation { continuation in
            let gate = DataReplyGate(continuation)
            guard let remote = link.remoteObjectProxyWithErrorHandler({ error in gate.finish(nil, error: error as NSError) }) as? VeluneProxyIPC else {
                gate.finish(nil, error: NSError(domain: "VeluneProxy", code: -2, userInfo: nil))
                return
            }
            remote.apply(port, attemptID: attemptID, bypassDomains: effectiveBypass) { gate.finish($0) }
            DispatchQueue.global().asyncAfter(deadline: .now() + 60) {
                gate.finish(nil, error: NSError(domain: "VeluneProxy", code: -3, userInfo: nil))
            }
        }
        guard let data, let reply = try? JSONDecoder().decode(ProxyOperationReply.self, from: data) else {
            let stage = xpcError.map { "xpcApply_\($0.code)" } ?? "xpcDecodeOrTimeout"
            return ProxyOperationReply(result: .agentUnavailable, stage: stage)
        }
        return reply
    }

    private func sendRestore(_ link: NSXPCConnection, expectedPort: Int) async -> ProxyOperationReply {
        let (data, xpcError) = await withCheckedContinuation { continuation in
            let gate = DataReplyGate(continuation)
            guard let remote = link.remoteObjectProxyWithErrorHandler({ error in gate.finish(nil, error: error as NSError) }) as? VeluneProxyIPC else {
                gate.finish(nil, error: NSError(domain: "VeluneProxy", code: -2, userInfo: nil))
                return
            }
            remote.restore(expectedPort) { gate.finish($0) }
            DispatchQueue.global().asyncAfter(deadline: .now() + 30) {
                gate.finish(nil, error: NSError(domain: "VeluneProxy", code: -3, userInfo: nil))
            }
        }
        guard let data, let reply = try? JSONDecoder().decode(ProxyOperationReply.self, from: data) else {
            let stage = xpcError.map { "xpcRestore_\($0.code)" } ?? "xpcRestoreTimeout"
            return ProxyOperationReply(result: .restoreFailed, stage: stage)
        }
        return reply
    }

    /// 助手连接丢失时，先检查系统代理是否仍指向本机端口；若仍指向则尝试一次重连恢复，失败时保留监听防断网。
    private func agentLost(_ attempt: UUID) async {
        guard generation == attempt else { return }
        if let activePort = port, matchesAnyField(activePort) {
            if let retryLink = makeConnection() {
                retryLink.resume()
                let reply = await sendRestore(retryLink, expectedPort: activePort)
                retryLink.invalidate()
                if reply.proxyResult == .ok {
                    issue = .agentUnavailable
                    await shutDown()
                    return
                }
            }
            _ = record(.restoreFailed, stage: .disconnectRestore, detailCode: "agentLostKeptListening")
            return
        }
        _ = record(session == nil ? .agentUnavailable : .restoreFailed, stage: .disconnectRestore, detailCode: "agentLost")
        await shutDown()
    }

    private func shutDown() async {
        stopNetworkServiceObserver()
        generation = UUID()
        connection?.invalidate()
        connection = nil
        session = nil
        port = nil
        let previous = routing
        routing = nil
        if let previous { await Task.detached { previous.stop() }.value }
    }

    /// 监听主网络服务切换（如 Wi-Fi <-> 有线）；切换时安全恢复旧服务代理并提示用户重新连接。
    private func startNetworkServiceObserver(attempt: UUID) {
        stopNetworkServiceObserver()
        let initialService = Self.currentPrimaryServiceID()
        let context = UnsafeMutableRawPointer(Unmanaged.passRetained(NetworkObserverBox { [weak self] in
            Task { @MainActor in
                guard let self, self.generation == attempt, self.port != nil else { return }
                let latest = Self.currentPrimaryServiceID()
                guard latest != initialService else { return }
                self.networkChangedNotice = "网络已切换，已恢复原网络代理，请重新连接。"
                await self.stop()
                await self.onNetworkReset?()
            }
        }).toOpaque())
        var storeContext = SCDynamicStoreContext(version: 0, info: context, retain: nil, release: { pointer in
            Unmanaged<NetworkObserverBox>.fromOpaque(pointer).release()
        }, copyDescription: nil)
        guard let store = SCDynamicStoreCreate(nil, "Velune.NetworkObserver" as CFString, { _, _, info in
            guard let info else { return }
            Unmanaged<NetworkObserverBox>.fromOpaque(info).takeUnretainedValue().callback()
        }, &storeContext) else {
            Unmanaged<NetworkObserverBox>.fromOpaque(context).release()
            return
        }
        let keys = ["State:/Network/Global/IPv4", "State:/Network/Global/IPv6"] as CFArray
        SCDynamicStoreSetNotificationKeys(store, keys, nil)
        SCDynamicStoreSetDispatchQueue(store, .main)
        networkStore = store
    }

    private func stopNetworkServiceObserver() {
        if let store = networkStore {
            SCDynamicStoreSetDispatchQueue(store, nil)
            networkStore = nil
        }
    }

    private static func currentPrimaryServiceID() -> String? {
        guard let store = SCDynamicStoreCreate(nil, "Velune" as CFString, nil, nil) else { return nil }
        for family in ["IPv4", "IPv6"] {
            let key = "State:/Network/Global/" + family
            if let id = (SCDynamicStoreCopyValue(store, key as CFString) as? [String: Any])?["PrimaryService"] as? String,
               !id.isEmpty {
                return id
            }
        }
        return nil
    }

    /// 实际向回环代理端口发起 HTTP OPTIONS 检测，确保代理协议监听就绪而非仅 TCP 可连。
    private static func probeLocalProxy(port: Int) async -> Bool {
        await Task.detached(priority: .userInitiated) {
            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = in_port_t(port).bigEndian
            addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
            let fd = socket(AF_INET, SOCK_STREAM, 0)
            guard fd >= 0 else { return false }
            defer { close(fd) }
            var timeout = timeval(tv_sec: 2, tv_usec: 0)
            setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
            setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
            let connected = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
                }
            }
            guard connected else { return false }
            let probe = "CONNECT 127.0.0.1:0 HTTP/1.1\r\nHost: 127.0.0.1:0\r\n\r\n"
            let sent = probe.utf8.withContiguousStorageIfAvailable { buf -> Int in
                Darwin.send(fd, buf.baseAddress, buf.count, 0)
            } ?? -1
            guard sent > 0 else { return false }
            var buffer = [UInt8](repeating: 0, count: 64)
            let received = Darwin.recv(fd, &buffer, buffer.count, 0)
            guard received > 0 else { return false }
            let head = String(decoding: buffer.prefix(received), as: UTF8.self)
            return head.hasPrefix("HTTP/1.")
        }.value
    }
}

private final class NetworkObserverBox: @unchecked Sendable {
    let callback: @Sendable () -> Void
    init(_ callback: @escaping @Sendable () -> Void) { self.callback = callback }
}
#endif
