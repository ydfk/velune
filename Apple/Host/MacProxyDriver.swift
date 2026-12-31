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

enum MacCoreBackend: Equatable {
    case none
    case inProcess
    case tunDaemon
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

/// 在非隔离上下文中安装和调用 NSXPCConnection 回调，避免 Swift 6 将 Objective-C
/// error/reply/invalidation 闭包隐式标记为 @MainActor 而在 XPC 后台队列触发断言崩溃。
private enum ProxyXPCInvoker {
    static func installDisconnectHandlers(on link: NSXPCConnection, onDisconnect: @escaping @Sendable () -> Void) {
        link.invalidationHandler = { onDisconnect() }
        link.interruptionHandler = { onDisconnect() }
    }

    static func invokeInspect(on link: NSXPCConnection, gate: DataReplyGate) {
        guard let remote = link.remoteObjectProxyWithErrorHandler({ error in
            gate.finish(nil, error: error as NSError)
        }) as? VeluneProxyIPC else {
            gate.finish(nil, error: NSError(domain: "VeluneProxy", code: -2, userInfo: nil))
            return
        }
        remote.inspect { gate.finish($0) }
        DispatchQueue.global().asyncAfter(deadline: .now() + 5) {
            gate.finish(nil, error: NSError(domain: "VeluneProxy", code: -3, userInfo: [NSLocalizedDescriptionKey: "timeout"]))
        }
    }

    static func invokeApply(
        on link: NSXPCConnection,
        port: Int,
        attemptID: String,
        bypassDomains: [String],
        gate: DataReplyGate
    ) {
        guard let remote = link.remoteObjectProxyWithErrorHandler({ error in
            gate.finish(nil, error: error as NSError)
        }) as? VeluneProxyIPC else {
            gate.finish(nil, error: NSError(domain: "VeluneProxy", code: -2, userInfo: nil))
            return
        }
        remote.apply(port, attemptID: attemptID, bypassDomains: bypassDomains) { gate.finish($0) }
        DispatchQueue.global().asyncAfter(deadline: .now() + 60) {
            gate.finish(nil, error: NSError(domain: "VeluneProxy", code: -3, userInfo: nil))
        }
    }

    static func invokeRestore(on link: NSXPCConnection, expectedPort: Int, gate: DataReplyGate) {
        guard let remote = link.remoteObjectProxyWithErrorHandler({ error in
            gate.finish(nil, error: error as NSError)
        }) as? VeluneProxyIPC else {
            gate.finish(nil, error: NSError(domain: "VeluneProxy", code: -2, userInfo: nil))
            return
        }
        remote.restore(expectedPort) { gate.finish($0) }
        DispatchQueue.global().asyncAfter(deadline: .now() + 30) {
            gate.finish(nil, error: NSError(domain: "VeluneProxy", code: -3, userInfo: nil))
        }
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
    private var daemonReadyForStart = false
    private var appliedProxyPort: Int?

    private(set) var issue: ProxyResult?
    private(set) var detail: TunnelFailureDetail?
    private(set) var port: Int?
    private(set) var networkChangedNotice: String?
    private(set) var pendingRecoveryLease: ProxyInspectionReport?
    private(set) var activeBackend: MacCoreBackend = .none
    private(set) var isSystemProxyActive = false
    private(set) var isTogglingAccessMode = false

    var onNetworkReset: (@MainActor () async -> Void)? {
        didSet {
            tunDriver.onUnexpectedDisconnect = { [weak self] in
                await self?.handleUnexpectedTunDaemonLoss()
            }
        }
    }

    /// 检查当前应用包内是否嵌入了特权 TUN 守护进程；统一版 macOS 同时支持系统代理与原生 utun TUN。
    static var isTunDaemonEmbedded: Bool {
        MacTunDriver.isEmbedded
    }

    var systemProxyEnabled: Bool {
        didSet {
            UserDefaults.standard.set(systemProxyEnabled, forKey: "velune.mac.systemProxyEnabled")
            if !isCoreRunning {
                issue = nil
                detail = nil
                networkChangedNotice = nil
            }
        }
    }

    var tunEnabled: Bool {
        didSet {
            if !Self.isTunDaemonEmbedded && tunEnabled {
                tunEnabled = false
                return
            }
            UserDefaults.standard.set(tunEnabled, forKey: "velune.mac.tunEnabled")
            UserDefaults.standard.set(tunEnabled, forKey: "velune.useTunnel")
            if !isCoreRunning {
                issue = nil
                detail = nil
                networkChangedNotice = nil
            }
        }
    }

    var isTunActive: Bool {
        activeBackend == .tunDaemon && tunDriver.isTunActive
    }

    var isCoreRunning: Bool {
        activeBackend != .none && session != nil
    }

    /// 若后台守护进程已授权启用，优先使用守护进程托管核心，使运行中可零重启热开关 TUN。
    var shouldPreferTunDaemon: Bool {
        Self.isTunDaemonEmbedded && tunDriver.daemonStatus == .enabled
    }

    var accessStatusSummary: String {
        switch (isTunActive, isSystemProxyActive) {
        case (true, true): return "TUN + 系统代理"
        case (true, false): return "TUN"
        case (false, true): return "系统代理"
        case (false, false): return "仅本地端口"
        }
    }

    var desiredAccessSummary: String {
        switch (tunEnabled, systemProxyEnabled) {
        case (true, true): return "TUN + 系统代理"
        case (true, false): return "TUN"
        case (false, true): return "系统代理"
        case (false, false): return "仅本地端口"
        }
    }

    var accessSummaryForDisplay: String {
        isCoreRunning ? accessStatusSummary : desiredAccessSummary
    }

    var tunOptions = TunStartOptions()

    var activeTunDeviceName: String? {
        isTunActive ? tunDriver.activeDeviceName : nil
    }

    var activeMixedPort: Int? {
        switch activeBackend {
        case .tunDaemon: return tunDriver.activeMixedPort
        case .inProcess: return port
        case .none: return nil
        }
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

    init() {
        let defaults = UserDefaults.standard
        let hasNewKeys = defaults.object(forKey: "velune.mac.systemProxyEnabled") != nil
            || defaults.object(forKey: "velune.mac.tunEnabled") != nil
        if hasNewKeys {
            systemProxyEnabled = defaults.object(forKey: "velune.mac.systemProxyEnabled") as? Bool ?? true
            tunEnabled = Self.isTunDaemonEmbedded && (defaults.object(forKey: "velune.mac.tunEnabled") as? Bool ?? false)
        } else if defaults.object(forKey: "velune.useTunnel") != nil {
            let oldUseTunnel = defaults.bool(forKey: "velune.useTunnel")
            let initialTun = Self.isTunDaemonEmbedded && oldUseTunnel
            let initialSystemProxy = !initialTun
            tunEnabled = initialTun
            systemProxyEnabled = initialSystemProxy
            defaults.set(initialSystemProxy, forKey: "velune.mac.systemProxyEnabled")
            defaults.set(initialTun, forKey: "velune.mac.tunEnabled")
        } else {
            systemProxyEnabled = true
            tunEnabled = false
        }
    }

    func applyPortSettings(port: Int, allowLAN: Bool) {
        let clamped = (port == 0 || (1024...65535).contains(port)) ? port : 7890
        self.configuredPort = clamped
        self.allowLAN = allowLAN
    }

    var targetKind: ConnectionTarget {
        (isCoreRunning ? isTunActive : tunEnabled) ? .macTunnel : .macSystemProxy
    }

    var lastFailureDetail: TunnelFailureDetail? {
        if let detail { return detail }
        return tunDriver.lastFailureDetail
    }

    func attemptStageTimings(for attemptID: UUID) -> [StageTiming] {
        let proxyTimings = timingsByAttempt[attemptID] ?? []
        if activeBackend == .tunDaemon || tunEnabled {
            return tunDriver.attemptStageTimings(for: attemptID) + proxyTimings
        }
        return proxyTimings
    }

    func lastReportedStage(for identity: TunnelIdentity, attemptID: UUID?) -> AttemptStage? {
        detail?.stage ?? tunDriver.lastReportedStage(for: identity, attemptID: attemptID)
    }

    func currentStatus() async throws -> SystemTunnelStatus {
        if activeBackend == .tunDaemon {
            let status = tunDriver.currentStatus()
            return status == .connected && session != nil ? .connected : .disconnected
        }
        return session == nil ? .disconnected : .connected
    }

    /// 应用启动时执行的只读检查：绝不弹授权、不改系统代理、不调用 VPN API。
    func inspectStartupState() async {
        guard service.status == .enabled else {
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
        if tunDriver.consumeApprovedRetryFlag() {
            return true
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
                lastError = await MacServiceRegistrar.reregister(service)
            } else {
                try? await Task.sleep(for: .milliseconds(150))
            }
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
                             customMessage: "当前应用未从「应用程序」启动（macOS 后台代理助手要求安装到 /Applications）。请将新版 Velune.app 覆盖到「应用程序」后重新启动，或先开启 TUN 模式。")
            }
            throw record(.agentUnavailable, stage: .authorization, errorDomain: lastError?.domain,
                         errorCode: lastError?.code, detailCode: "register_\(statusName)",
                         customMessage: "代理助手未启用（状态：\(statusName)）。请在「系统设置 → 通用 → 登录项与扩展」开启微澜后台权限，或退出旧版后从「应用程序」重新启动新版。")
        }
    }

    private func prepareSystemProxyAgent() async throws {
        try await registerAgentIfNeeded()

        // 验证 XPC 连通性；若刚更新版本导致旧 launchd 句柄失效或协议不匹配，按退避策略重新注册并做二次探活。
        var outcome = await inspectViaTransientXPC()
        if outcome.report == nil {
            let registerError = await MacServiceRegistrar.reregister(service)
            if registerError != nil && service.status != .enabled {
                outcome = (nil, registerError)
            } else {
                try? await Task.sleep(for: .milliseconds(200))
                outcome = await inspectViaTransientXPC()
                if outcome.report == nil && service.status == .enabled {
                    try? await Task.sleep(for: .milliseconds(350))
                    outcome = await inspectViaTransientXPC()
                }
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

    private func effectiveTunOptions(tunEnabled: Bool, enableMixedPort: Bool) -> TunStartOptions {
        var opts = tunOptions
        opts.tunEnabled = tunEnabled
        opts.enableMixedPort = enableMixedPort
        opts.mixedPort = configuredPort
        opts.allowLAN = allowLAN
        return opts
    }

    func configure() async throws {
        issue = nil
        detail = nil
        networkChangedNotice = nil
        daemonReadyForStart = false

        let preferDaemon = tunEnabled || shouldPreferTunDaemon
        if preferDaemon {
            do {
                try await tunDriver.configure()
                daemonReadyForStart = true
            } catch {
                if tunEnabled {
                    throw error
                }
                // 仅当用户未强制开启 TUN 时，守护进程暂不可用可平滑回退至进程内核心。
                daemonReadyForStart = false
            }
        }
        if systemProxyEnabled {
            try await prepareSystemProxyAgent()
        }
    }

    func start(_ identity: TunnelIdentity) async throws {
        try await start(identity, attemptID: UUID())
    }

    func start(_ identity: TunnelIdentity, attemptID: UUID) async throws {
        timingsByAttempt[attemptID] = []
        let attempt = UUID()
        generation = attempt

        if tunEnabled || daemonReadyForStart {
            let needMixedPort = tunOptions.enableMixedPort || systemProxyEnabled || !tunEnabled
            let opts = effectiveTunOptions(tunEnabled: tunEnabled, enableMixedPort: needMixedPort)
            try await tunDriver.start(identity, attemptID: attemptID, options: opts)
            guard generation == attempt else {
                await tunDriver.stop()
                throw CancellationError()
            }
            activeBackend = .tunDaemon
            session = try await tunDriver.report()
            if systemProxyEnabled {
                if let mixedPort = tunDriver.activeMixedPort, mixedPort > 0 {
                    do {
                        try await enableSystemProxyOnRunningPort(mixedPort, attempt: attempt, attemptID: attemptID)
                    } catch {
                        if !tunEnabled {
                            await tunDriver.stop()
                            activeBackend = .none
                            session = nil
                            throw error
                        }
                        // TUN 已成功运行，系统代理写入失败时不强行杀死 TUN，仅就地提示。
                        networkChangedNotice = detail?.userMessage ?? "TUN 已启动，但系统代理未能开启。"
                    }
                } else {
                    networkChangedNotice = "TUN 已启动，但混合代理端口不可用，暂未开启系统代理。"
                }
            }
            return
        }

        guard let root = TunnelIdentifiers.macRuntimeContainerURL()
        else { throw record(.coreFailed, stage: .coreStart, detailCode: "appGroupMissing") }

        let (runtime, number) = try await startInProcessCore(identity, root: root, attemptID: attemptID)
        guard generation == attempt else {
            await Task.detached { runtime.stop() }.value
            throw CancellationError()
        }
        routing = runtime
        port = number
        activeBackend = .inProcess
        session = ProviderReport(phase: .running, sessionID: attempt, identity: identity, restoration: runtime.restoration)

        if systemProxyEnabled {
            do {
                try await enableSystemProxyOnRunningPort(number, attempt: attempt, attemptID: attemptID)
            } catch {
                await shutDown()
                throw error
            }
        }
    }

    /// 在运行中独立开启或关闭系统代理，绝不退出代理核心或 TUN。
    @discardableResult
    func setSystemProxyEnabledLive(_ enabled: Bool) async -> Bool {
        systemProxyEnabled = enabled
        guard isCoreRunning else { return true }
        guard !isTogglingAccessMode else { return false }
        isTogglingAccessMode = true
        defer { isTogglingAccessMode = false }

        issue = nil
        detail = nil
        networkChangedNotice = nil

        if enabled {
            if isSystemProxyActive { return true }
            if activeBackend == .tunDaemon && (tunDriver.activeMixedPort ?? 0) <= 0 {
                let opts = effectiveTunOptions(tunEnabled: isTunActive, enableMixedPort: true)
                do {
                    try await tunDriver.setTunEnabled(isTunActive, options: opts)
                } catch {
                    return false
                }
            }
            guard let targetPort = activeMixedPort, targetPort > 0 else {
                _ = record(.coreFailed, stage: .systemApply, detailCode: "mixedPortUnavailable",
                           customMessage: "当前核心未监听本地混合代理端口，请先在「核心设置」中开启本地混合端口或重启代理。")
                return false
            }
            do {
                try await prepareSystemProxyAgent()
                try await enableSystemProxyOnRunningPort(targetPort, attempt: session?.sessionID ?? generation, attemptID: UUID())
                return true
            } catch {
                return false
            }
        } else {
            guard isSystemProxyActive else { return true }
            stopNetworkServiceObserver()
            let targetPort = appliedProxyPort ?? activeMixedPort ?? 0
            if targetPort > 0 {
                let link = connection ?? makeConnection()
                guard let link else {
                    _ = record(.restoreFailed, stage: .disconnectRestore, detailCode: "agentUnreachable")
                    return false
                }
                if connection == nil { link.resume() }
                let reply = await sendRestore(link, expectedPort: targetPort)
                if connection == nil { link.invalidate() }
                guard reply.proxyResult == .ok else {
                    _ = record(.restoreFailed, stage: .disconnectRestore, scErrorCode: reply.scErrorCode, osStatus: reply.osStatus, detailCode: reply.stage)
                    return false
                }
            }
            connection?.invalidate()
            connection = nil
            appliedProxyPort = nil
            isSystemProxyActive = false
            return true
        }
    }

    /// 在运行中独立开启或关闭 TUN 模式：
    /// - 已由守护进程托管核心时，零重启热切换 utun，代理核心、节点选择与混合端口完全不退出。
    /// - 当前处于进程内核心且首次开启 TUN 时，无缝升级至守护进程并保留系统代理状态。
    @discardableResult
    func setTunEnabledLive(_ enabled: Bool, upgradeIdentity: TunnelIdentity? = nil) async -> Bool {
        let clamped = Self.isTunDaemonEmbedded && enabled
        tunEnabled = clamped
        guard isCoreRunning else { return true }
        guard !isTogglingAccessMode else { return false }
        isTogglingAccessMode = true
        defer { isTogglingAccessMode = false }

        issue = nil
        detail = nil
        networkChangedNotice = nil

        switch activeBackend {
        case .none:
            return true
        case .tunDaemon:
            let needMixedPort = !clamped || tunOptions.enableMixedPort || isSystemProxyActive
            let opts = effectiveTunOptions(tunEnabled: clamped, enableMixedPort: needMixedPort)
            let oldProxyPort = appliedProxyPort
            do {
                try await tunDriver.setTunEnabled(clamped, options: opts)
            } catch {
                // 若是开启失败且用户期望保持原状态，回退持久化标记并保留核心运行。
                if clamped {
                    tunEnabled = false
                }
                return false
            }
            if !clamped && isSystemProxyActive,
               let newPort = tunDriver.activeMixedPort, newPort > 0,
               let oldProxyPort, newPort != oldProxyPort {
                await rebindSystemProxyPort(from: oldProxyPort, to: newPort)
            }
            return true
        case .inProcess:
            guard clamped else { return true }
            guard let upgradeIdentity else {
                tunEnabled = false
                _ = record(.coreFailed, stage: .coreStart, detailCode: "missingTunSnapshot",
                           customMessage: "尚未准备好 TUN 运行配置，请稍后重试。")
                return false
            }
            do {
                try await tunDriver.configure()
            } catch {
                tunEnabled = false
                return false
            }
            let previousIdentity = session?.identity
            let wasProxyActive = isSystemProxyActive
            let oldProxyPort = appliedProxyPort

            // 仅暂停进程内核心以释放固定端口；保留系统代理租约待守护进程就绪后继续复用或重绑。
            stopNetworkServiceObserver()
            let previousRouting = routing
            routing = nil
            port = nil
            if let previousRouting {
                await Task.detached { previousRouting.stop() }.value
            }

            let opts = effectiveTunOptions(tunEnabled: true, enableMixedPort: true)
            do {
                let attemptID = UUID()
                try await tunDriver.start(upgradeIdentity, attemptID: attemptID, options: opts)
                let newReport = try await tunDriver.report()
                activeBackend = .tunDaemon
                session = newReport
                generation = newReport.sessionID ?? UUID()
                if wasProxyActive, let newPort = tunDriver.activeMixedPort, newPort > 0 {
                    if let oldProxyPort, oldProxyPort != newPort {
                        await rebindSystemProxyPort(from: oldProxyPort, to: newPort)
                    } else {
                        appliedProxyPort = newPort
                        startNetworkServiceObserver(attempt: generation)
                    }
                }
                await onNetworkReset?()
                return true
            } catch {
                let tunError = tunDriver.issue
                let tunDetail = tunDriver.detail
                tunEnabled = false
                // 尽力恢复原进程内核心，避免用户代理意外中断。
                if let previousIdentity, let root = TunnelIdentifiers.macRuntimeContainerURL(),
                   let (restored, restoredPort) = try? await startInProcessCore(previousIdentity, root: root, attemptID: UUID()) {
                    routing = restored
                    port = restoredPort
                    activeBackend = .inProcess
                    let restoredSession = ProviderReport(phase: .running, sessionID: UUID(), identity: previousIdentity, restoration: restored.restoration)
                    session = restoredSession
                    generation = restoredSession.sessionID ?? UUID()
                    if wasProxyActive {
                        if let oldProxyPort, oldProxyPort != restoredPort {
                            await rebindSystemProxyPort(from: oldProxyPort, to: restoredPort)
                        } else {
                            appliedProxyPort = restoredPort
                            startNetworkServiceObserver(attempt: generation)
                        }
                    }
                    await onNetworkReset?()
                } else {
                    activeBackend = .none
                    session = nil
                    if wasProxyActive, let oldProxyPort {
                        let link = connection ?? makeConnection()
                        if let link {
                            if connection == nil { link.resume() }
                            _ = await sendRestore(link, expectedPort: oldProxyPort)
                            if connection == nil { link.invalidate() }
                        }
                        connection?.invalidate()
                        connection = nil
                        appliedProxyPort = nil
                        isSystemProxyActive = false
                    }
                }
                if let tunDetail {
                    detail = tunDetail
                } else if let tunError {
                    detail = TunnelFailureDetail(kind: tunError.code, stage: .coreStart, userMessage: tunError.message)
                }
                return false
            }
        }
    }

    func stop() async {
        stopNetworkServiceObserver()
        if isSystemProxyActive, let activePort = appliedProxyPort {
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
        connection?.invalidate()
        connection = nil
        appliedProxyPort = nil
        isSystemProxyActive = false

        if activeBackend == .tunDaemon {
            await tunDriver.stop()
        }
        await shutDown()
    }

    func report() async throws -> ProviderReport {
        if activeBackend == .tunDaemon {
            let live = try await tunDriver.report()
            session = live
            checkSystemProxyStillApplied()
            return live
        }
        guard let session else { throw TunnelControlError.providerUnreachable }
        // 系统代理被外部关闭时仅更新开关状态并提示，不误判代理核心已断开。
        checkSystemProxyStillApplied()
        return session
    }

    func control(_ request: CoreControlRequest, session: ProviderReport) async throws -> CoreControlReply {
        if activeBackend == .tunDaemon {
            return try await tunDriver.control(request, session: session)
        }
        guard let routing, self.session == session else { throw CoreControlFailure.notRunning }
        let reply = try await Task.detached { try routing.control(request) }.value
        guard self.session == session else { throw CoreControlFailure.notRunning }
        return reply
    }

    func showApproval(attemptID: UUID? = nil) {
        if tunEnabled {
            tunDriver.showApproval(attemptID: attemptID)
            return
        }
        pendingApprovalAttemptID = attemptID
        SMAppService.openSystemSettingsLoginItems()
    }

    // MARK: - 内部辅件

    private func startInProcessCore(_ identity: TunnelIdentity, root: URL, attemptID: UUID) async throws -> (DeviceRoutingRuntime, Int) {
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
                customMessage: "本地代理端口 \(busyPort) 已被其他程序占用，请前往「核心设置」修改端口后重试。"
            )
        } catch {
            appendTiming(attemptID, .coreStart, start: coreBegin, succeeded: false, detailCode: "coreStartFailed")
            throw record(.coreFailed, stage: .coreStart)
        }
        appendTiming(attemptID, .coreStart, start: coreBegin, succeeded: true)
        return prepared
    }

    private func enableSystemProxyOnRunningPort(_ number: Int, attempt: UUID, attemptID: UUID) async throws {
        let probeBegin = monotonicMs()
        let probeOK = await Self.probeLocalProxy(port: number)
        appendTiming(attemptID, .localProxyProbe, start: probeBegin, succeeded: probeOK, detailCode: probeOK ? "ok" : "probeFailed")
        guard probeOK else {
            throw record(.coreFailed, stage: .localProxyProbe, detailCode: "probeFailed")
        }

        connection?.invalidate()
        guard let link = makeConnection() else {
            throw record(.agentUnavailable, stage: .systemApply)
        }
        ProxyXPCInvoker.installDisconnectHandlers(on: link) { [weak self] in
            Task { @MainActor in await self?.agentLost(attempt) }
        }
        connection = link
        link.resume()

        let applyBegin = monotonicMs()
        let reply = await sendApply(link, port: number, attemptID: attemptID.uuidString)
        let result = reply.proxyResult
        appendTiming(
            attemptID, .systemApply, start: applyBegin, succeeded: result == .ok,
            errorDomain: reply.scErrorCode != nil ? "SCError" : (reply.osStatus != nil ? "OSStatus" : nil),
            errorCode: reply.scErrorCode.map(Int.init) ?? reply.osStatus.map(Int.init),
            detailCode: reply.stage
        )
        guard result == .ok else {
            connection?.invalidate()
            connection = nil
            throw record(result, stage: .systemApply, scErrorCode: reply.scErrorCode, osStatus: reply.osStatus, detailCode: reply.stage)
        }

        pendingRecoveryLease = nil
        appliedProxyPort = number
        isSystemProxyActive = true

        // 独立回读系统代理动态存储，确认两个代理字段均已生效。
        let readbackBegin = monotonicMs()
        for _ in 0..<20 {
            if isApplied(number) {
                appendTiming(attemptID, .readbackVerify, start: readbackBegin, succeeded: true)
                startNetworkServiceObserver(attempt: attempt)
                return
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        appendTiming(attemptID, .readbackVerify, start: readbackBegin, succeeded: false, detailCode: "readbackTimeout")
        isSystemProxyActive = false
        appliedProxyPort = nil
        throw record(.inactive, stage: .readbackVerify, detailCode: "readbackTimeout")
    }

    private func rebindSystemProxyPort(from oldPort: Int, to newPort: Int) async {
        let link = connection ?? makeConnection()
        guard let link else {
            isSystemProxyActive = false
            appliedProxyPort = nil
            return
        }
        if connection == nil {
            connection = link
            link.resume()
        }
        _ = await sendRestore(link, expectedPort: oldPort)
        let reply = await sendApply(link, port: newPort, attemptID: UUID().uuidString)
        if reply.proxyResult == .ok {
            appliedProxyPort = newPort
            isSystemProxyActive = true
            startNetworkServiceObserver(attempt: session?.sessionID ?? generation)
        } else {
            isSystemProxyActive = false
            appliedProxyPort = nil
            networkChangedNotice = "已切换接入模式，请重新开启系统代理。"
        }
    }

    private func checkSystemProxyStillApplied() {
        guard isSystemProxyActive, let activePort = appliedProxyPort else { return }
        if !isApplied(activePort) {
            stopNetworkServiceObserver()
            isSystemProxyActive = false
            appliedProxyPort = nil
            connection?.invalidate()
            connection = nil
            networkChangedNotice = "系统代理已被外部修改，可点击「系统代理」重新开启。"
        }
    }

    private func handleUnexpectedTunDaemonLoss() async {
        if isSystemProxyActive, let activePort = appliedProxyPort {
            let link = connection ?? makeConnection()
            if let link {
                if connection == nil { link.resume() }
                _ = await sendRestore(link, expectedPort: activePort)
                if connection == nil { link.invalidate() }
            }
        }
        stopNetworkServiceObserver()
        connection?.invalidate()
        connection = nil
        appliedProxyPort = nil
        isSystemProxyActive = false
        activeBackend = .none
        session = nil
        await onNetworkReset?()
    }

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
            ProxyXPCInvoker.invokeInspect(on: link, gate: gate)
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
            ProxyXPCInvoker.invokeApply(on: link, port: port, attemptID: attemptID, bypassDomains: effectiveBypass, gate: gate)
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
            ProxyXPCInvoker.invokeRestore(on: link, expectedPort: expectedPort, gate: gate)
        }
        guard let data, let reply = try? JSONDecoder().decode(ProxyOperationReply.self, from: data) else {
            let stage = xpcError.map { "xpcRestore_\($0.code)" } ?? "xpcRestoreTimeout"
            return ProxyOperationReply(result: .restoreFailed, stage: stage)
        }
        return reply
    }

    /// 助手连接丢失时，若当前未主动关闭系统代理，仅尝试恢复系统代理并更新状态，绝不关闭仍在运行的代理核心或 TUN。
    private func agentLost(_ attempt: UUID) async {
        guard isSystemProxyActive, let activePort = appliedProxyPort else { return }
        if matchesAnyField(activePort) {
            if let retryLink = makeConnection() {
                retryLink.resume()
                let reply = await sendRestore(retryLink, expectedPort: activePort)
                retryLink.invalidate()
                if reply.proxyResult == .ok {
                    isSystemProxyActive = false
                    appliedProxyPort = nil
                    connection = nil
                    stopNetworkServiceObserver()
                    networkChangedNotice = "代理助手已断开，已恢复系统代理（代理核心保持运行）。"
                    return
                }
            }
            _ = record(.restoreFailed, stage: .disconnectRestore, detailCode: "agentLostKeptListening")
            return
        }
        isSystemProxyActive = false
        appliedProxyPort = nil
        connection = nil
        stopNetworkServiceObserver()
    }

    private func shutDown() async {
        stopNetworkServiceObserver()
        generation = UUID()
        connection?.invalidate()
        connection = nil
        appliedProxyPort = nil
        isSystemProxyActive = false
        activeBackend = .none
        session = nil
        port = nil
        daemonReadyForStart = false
        let previous = routing
        routing = nil
        if let previous { await Task.detached { previous.stop() }.value }
    }

    /// 监听主网络服务切换（如 Wi-Fi <-> 有线）；切换时安全恢复旧网络的系统代理，不强杀代理核心或 TUN。
    private func startNetworkServiceObserver(attempt: UUID) {
        stopNetworkServiceObserver()
        let initialService = Self.currentPrimaryServiceID()
        let context = UnsafeMutableRawPointer(Unmanaged.passRetained(NetworkObserverBox { [weak self] in
            Task { @MainActor in
                guard let self, self.isSystemProxyActive, let activePort = self.appliedProxyPort else { return }
                let latest = Self.currentPrimaryServiceID()
                guard latest != initialService else { return }
                self.stopNetworkServiceObserver()
                let link = self.connection ?? self.makeConnection()
                if let link {
                    if self.connection == nil { link.resume() }
                    let reply = await self.sendRestore(link, expectedPort: activePort)
                    if self.connection == nil { link.invalidate() }
                    if reply.proxyResult == .ok {
                        self.isSystemProxyActive = false
                        self.appliedProxyPort = nil
                        self.connection?.invalidate()
                        self.connection = nil
                        self.networkChangedNotice = "网络已切换，已恢复原网络系统代理，可按需重新开启。"
                    }
                }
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

    /// 实际向回环代理端口发起 HTTP CONNECT 检测，确保代理协议监听就绪而非仅 TCP 可连。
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
