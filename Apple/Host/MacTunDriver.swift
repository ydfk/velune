#if os(macOS)
import Foundation
import Observation
import ServiceManagement

private final class TunDataReplyGate: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<(Data?, NSError?), Never>?

    init(_ value: CheckedContinuation<(Data?, NSError?), Never>) {
        continuation = value
    }

    func finish(_ data: Data?, error: NSError? = nil) {
        let target = lock.withLock {
            let current = continuation
            continuation = nil
            return current
        }
        target?.resume(returning: (data, error))
    }
}

private final class TunSyncReplyBox: @unchecked Sendable {
    private let lock = NSLock()
    private var finished = false
    private let semaphore = DispatchSemaphore(value: 0)
    var data: Data?
    var error: NSError?

    func resolve(data: Data?, error: NSError? = nil) {
        let shouldSignal = lock.withLock { () -> Bool in
            guard !finished else { return false }
            finished = true
            self.data = data
            self.error = error
            return true
        }
        if shouldSignal {
            semaphore.signal()
        }
    }

    func wait(timeoutSeconds: TimeInterval) -> Bool {
        semaphore.wait(timeout: .now() + timeoutSeconds) == .success
    }
}

/// 在非隔离上下文中安装和调用 NSXPCConnection 回调，避免 Swift 6 将 Objective-C
/// error/reply/invalidation 闭包隐式标记为 @MainActor 而在 XPC 后台队列触发断言崩溃。
private enum TunXPCInvoker {
    static func installDisconnectHandlers(on link: NSXPCConnection, onDisconnect: @escaping @Sendable () -> Void) {
        link.invalidationHandler = { onDisconnect() }
        link.interruptionHandler = { onDisconnect() }
    }

    static func invokeInspect(on link: NSXPCConnection, gate: TunDataReplyGate) {
        guard let remote = link.remoteObjectProxyWithErrorHandler({ error in
            gate.finish(nil, error: error as NSError)
        }) as? VeluneTunIPC else {
            gate.finish(nil, error: NSError(domain: "VeluneTun", code: -2, userInfo: nil))
            return
        }
        remote.inspect { gate.finish($0) }
        DispatchQueue.global().asyncAfter(deadline: .now() + 5) {
            gate.finish(nil, error: NSError(domain: "VeluneTun", code: -3, userInfo: [NSLocalizedDescriptionKey: "timeout"]))
        }
    }

    static func invokeStart(
        on link: NSXPCConnection,
        yaml: Data,
        metadata: Data,
        handles: [FileHandle],
        options: Data,
        gate: TunDataReplyGate
    ) {
        guard let remote = link.remoteObjectProxyWithErrorHandler({ error in
            gate.finish(nil, error: error as NSError)
        }) as? VeluneTunIPC else {
            gate.finish(nil, error: NSError(domain: "VeluneTun", code: -2, userInfo: nil))
            return
        }
        remote.startWithYaml(yaml, resourceMetadata: metadata, resourceHandles: handles, optionsData: options) {
            gate.finish($0)
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + 45) {
            gate.finish(nil, error: NSError(domain: "VeluneTun", code: -3, userInfo: [NSLocalizedDescriptionKey: "timeout"]))
        }
    }

    static func invokeSetTunEnabled(on link: NSXPCConnection, enabled: Bool, options: Data, gate: TunDataReplyGate) {
        guard let remote = link.remoteObjectProxyWithErrorHandler({ error in
            gate.finish(nil, error: error as NSError)
        }) as? VeluneTunIPC else {
            gate.finish(nil, error: NSError(domain: "VeluneTun", code: -2, userInfo: nil))
            return
        }
        remote.setTunEnabled(enabled, optionsData: options) {
            gate.finish($0)
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + 20) {
            gate.finish(nil, error: NSError(domain: "VeluneTun", code: -3, userInfo: [NSLocalizedDescriptionKey: "timeout"]))
        }
    }

    static func invokeStop(on link: NSXPCConnection, gate: TunDataReplyGate) {
        guard let remote = link.remoteObjectProxyWithErrorHandler({ error in
            gate.finish(nil, error: error as NSError)
        }) as? VeluneTunIPC else {
            gate.finish(nil, error: NSError(domain: "VeluneTun", code: -2, userInfo: nil))
            return
        }
        remote.stop { gate.finish($0) }
        DispatchQueue.global().asyncAfter(deadline: .now() + 5) {
            gate.finish(nil, error: NSError(domain: "VeluneTun", code: -3, userInfo: nil))
        }
    }
}

/// 将特权守护进程的 XPC control 方法适配为同步 RuntimeCoreControlling，直接复用 DeviceRoutingRuntime 与预选恢复逻辑。
private final class RemoteTunCoreControl: RuntimeCoreControlling, @unchecked Sendable {
    private let connection: NSXPCConnection
    private let stopCallback: @Sendable () -> Void

    init(connection: NSXPCConnection, stopCallback: @escaping @Sendable () -> Void) {
        self.connection = connection
        self.stopCallback = stopCallback
    }

    func control(_ request: CoreControlRequest) throws -> CoreControlReply {
        let encoded = try CoreControlCodec.encode(request)
        let box = TunSyncReplyBox()
        guard let remote = connection.remoteObjectProxyWithErrorHandler({ error in
            box.resolve(data: nil, error: error as NSError)
        }) as? VeluneTunIPC else {
            throw CoreControlFailure.notRunning
        }
        remote.control(encoded) { data in
            box.resolve(data: data)
        }
        let timeout: TimeInterval = request.command == .delay ? 12 : 5
        guard box.wait(timeoutSeconds: timeout) else {
            throw CoreControlFailure.timeout
        }
        guard let data = box.data else {
            throw CoreControlFailure.notRunning
        }
        return try CoreControlCodec.reply(from: data, matching: request)
    }

    func stop() {
        stopCallback()
    }
}

/// 在 SMAppService 注销后等待 BTM 代次收敛再退避重注册，
/// 规避升级覆盖后立刻 register() 触发 invalid record generation / EPERM (1) 的竞态。
@MainActor enum MacServiceRegistrar {
    static func reregister(_ service: SMAppService) async -> NSError? {
        try? await service.unregister()
        let delaysMs: [Int] = [350, 700, 1200]
        var lastError: NSError?
        for delayMs in delaysMs {
            try? await Task.sleep(for: .milliseconds(delayMs))
            do {
                try service.register()
                lastError = nil
            } catch {
                lastError = error as NSError
            }
            let status = service.status
            if status == .enabled || status == .requiresApproval {
                return nil
            }
        }
        return lastError
    }
}

/// macOS 原生 TUN 驱动：通过 SMAppService.daemon 管理的特权守护进程创建 utun 虚拟网卡，不依赖 NetworkExtension Provisioning Profile。
@MainActor @Observable final class MacTunDriver {
    private let service = SMAppService.daemon(plistName: TunIPC.plistName)
    private var connection: NSXPCConnection?
    private var routing: DeviceRoutingRuntime?
    private var session: ProviderReport?
    private var generation = UUID()
    private var timingsByAttempt: [UUID: [StageTiming]] = [:]
    private var pendingApprovalAttemptID: UUID?

    private(set) var issue: TunDaemonResult?
    private(set) var detail: TunnelFailureDetail?
    private(set) var activeDeviceName: String?
    private(set) var activeMixedPort: Int?
    private(set) var isTunActive = false
    private(set) var isCoreRunning = false
    var onUnexpectedDisconnect: (@MainActor () async -> Void)?

    /// 检查当前应用包内是否嵌入了特权 TUN 守护进程与 LaunchDaemon plist。
    static var isEmbedded: Bool {
        let contents = Bundle.main.bundleURL.appendingPathComponent("Contents", isDirectory: true)
        let plist = contents.appendingPathComponent("Library/LaunchDaemons/\(TunIPC.plistName)")
        let binary = contents.appendingPathComponent("MacOS/VeluneTunDaemon")
        let fm = FileManager.default
        return fm.fileExists(atPath: plist.path) && fm.fileExists(atPath: binary.path)
    }

    var daemonStatus: SMAppService.Status {
        service.status
    }

    var lastFailureDetail: TunnelFailureDetail? { detail }

    func attemptStageTimings(for attemptID: UUID) -> [StageTiming] {
        timingsByAttempt[attemptID] ?? []
    }

    func lastReportedStage(for identity: TunnelIdentity, attemptID: UUID?) -> AttemptStage? {
        detail?.stage
    }

    func currentStatus() -> SystemTunnelStatus {
        session == nil ? .disconnected : .connected
    }

    func consumeApprovedRetryFlag() -> Bool {
        guard pendingApprovalAttemptID != nil, service.status == .enabled else { return false }
        pendingApprovalAttemptID = nil
        return true
    }

    func clearPendingApprovalRetry() {
        pendingApprovalAttemptID = nil
    }

    func showApproval(attemptID: UUID? = nil) {
        pendingApprovalAttemptID = attemptID
        SMAppService.openSystemSettingsLoginItems()
    }

    /// 标记等待用户在系统设置中开启后台服务后自动重试连接（不立即跳转系统设置）。
    func armPendingApprovalRetry(attemptID: UUID? = nil) {
        pendingApprovalAttemptID = attemptID ?? UUID()
    }

    func configure() async throws {
        issue = nil
        detail = nil
        try await registerDaemonIfNeeded()

        // 验证 XPC 连通性；刚更新版本时按退避策略重新注册刷新 launchd 句柄，并留出冷启动探测余量。
        var outcome = await inspectViaTransientXPC()
        if outcome.report == nil {
            let registerError = await MacServiceRegistrar.reregister(service)
            if registerError != nil && service.status != .enabled {
                outcome = (nil, registerError)
            } else {
                try? await Task.sleep(for: .milliseconds(250))
                outcome = await inspectViaTransientXPC()
                if outcome.report == nil && service.status == .enabled {
                    try? await Task.sleep(for: .milliseconds(350))
                    outcome = await inspectViaTransientXPC()
                }
            }
        }
        guard let report = outcome.report else {
            let statusName = Self.smStatusCode(service.status)
            if service.status == .requiresApproval {
                throw record(.approvalRequired, stage: .authorization, detailCode: "sm_requiresApproval")
            }
            let suffix = outcome.error.map { "（\($0.domain) \($0.code)）" } ?? ""
            throw record(
                .daemonUnavailable,
                stage: .authorization,
                errorDomain: outcome.error?.domain,
                errorCode: outcome.error?.code,
                detailCode: "tunXpcInspect_\(statusName)",
                customMessage: "无法与 TUN 服务通信\(suffix)。请退出旧版并确认从「应用程序」启动新版微澜，再到「系统设置 → 通用 → 登录项与扩展」开启微澜后台服务。"
            )
        }
        guard report.isRoot else {
            throw record(.permissionDenied, stage: .authorization, detailCode: "daemonNotRoot")
        }
    }

    func start(_ identity: TunnelIdentity, attemptID: UUID, options: TunStartOptions) async throws {
        timingsByAttempt[attemptID] = []
        let attempt = UUID()
        generation = attempt
        guard let root = TunnelIdentifiers.macRuntimeContainerURL() else {
            throw record(.startFailed, stage: .snapshotRead, detailCode: "containerMissing")
        }

        let readBegin = monotonicMs()
        let snapshot: SnapshotConfiguration
        do {
            snapshot = try await Task.detached(priority: .userInitiated) {
                try SnapshotReader.configuration(for: identity.revisionID, in: root)
            }.value
            guard snapshot.revisionID == identity.revisionID, snapshot.profileID == identity.profileID else {
                throw TunnelControlError.providerMismatch
            }
        } catch {
            appendTiming(attemptID, .snapshotRead, start: readBegin, succeeded: false, detailCode: "snapshotReadFailed")
            throw record(.invalidConfiguration, stage: .snapshotRead)
        }
        appendTiming(attemptID, .snapshotRead, start: readBegin, succeeded: true)

        guard let link = makeConnection() else {
            throw record(.daemonUnavailable, stage: .coreStart)
        }
        TunXPCInvoker.installDisconnectHandlers(on: link) { [weak self] in
            Task { @MainActor in await self?.daemonLost(attempt) }
        }
        connection = link
        link.resume()

        // 由宿主以当前用户身份打开只读 FileHandle 传递给守护进程，守护进程流式校验 SHA-256。
        let stageBegin = monotonicMs()
        var metadata: [TunResourceTransfer] = []
        var handles: [FileHandle] = []
        defer {
            for handle in handles { try? handle.close() }
        }
        do {
            for location in snapshot.runtimeResources {
                let handle = try FileHandle(forReadingFrom: location.source)
                handles.append(handle)
                metadata.append(TunResourceTransfer(
                    filename: location.filename,
                    byteCount: location.byteCount,
                    digest: location.digest
                ))
            }
        } catch {
            appendTiming(attemptID, .runtimeStage, start: stageBegin, succeeded: false, detailCode: "openResourceHandleFailed")
            await tearDownConnection()
            throw record(.resourceValidationFailed, stage: .runtimeStage)
        }
        appendTiming(attemptID, .runtimeStage, start: stageBegin, succeeded: true)

        let metadataData = (try? JSONEncoder().encode(metadata)) ?? Data("[]".utf8)
        let optionsData = (try? JSONEncoder().encode(options)) ?? Data("{}".utf8)

        let coreBegin = monotonicMs()
        let reply = await sendStart(link, yaml: snapshot.yaml, metadata: metadataData, handles: handles, options: optionsData)
        guard generation == attempt else {
            await tearDownConnection()
            throw CancellationError()
        }
        let result = reply.daemonResult
        appendTiming(
            attemptID, .coreStart, start: coreBegin, succeeded: result == .ok,
            detailCode: reply.detail ?? reply.stage
        )
        guard result == .ok else {
            await tearDownConnection()
            let message: String? = reply.detail.flatMap { detailText in
                result == .startFailed ? "\(result.message)（\(detailText)）" : nil
            }
            throw record(result, stage: .coreStart, detailCode: reply.detail ?? reply.stage, customMessage: message)
        }

        let preparation = snapshot.sourceRevisionID.map {
            RoutingPreparationIdentity(sourceRevisionID: $0, yaml: snapshot.yaml)
        }
        let remoteCore = RemoteTunCoreControl(connection: link) {}
        let activeRouting = await Task.detached(priority: .userInitiated) {
            DeviceRoutingRuntime(
                core: remoteCore,
                store: DeviceRoutingStore(container: root),
                profileID: snapshot.profileID,
                preparation: preparation
            )
        }.value

        guard generation == attempt else {
            activeRouting.stop()
            await sendStop(link)
            await tearDownConnection()
            throw CancellationError()
        }

        routing = activeRouting
        isCoreRunning = true
        isTunActive = options.tunEnabled
        activeDeviceName = options.tunEnabled ? (reply.deviceName ?? "utun") : nil
        activeMixedPort = reply.boundPort
        session = ProviderReport(phase: .running, sessionID: attempt, identity: identity, restoration: activeRouting.restoration)
    }

    /// 在不停止守护进程内核的前提下动态开启或关闭 utun 虚拟网卡。
    func setTunEnabled(_ enabled: Bool, options: TunStartOptions) async throws {
        guard let link = connection, isCoreRunning else {
            throw record(.notRunning, stage: .coreStart, detailCode: "tunCoreNotRunning")
        }
        var requestOptions = options
        requestOptions.tunEnabled = enabled
        let optionsData = (try? JSONEncoder().encode(requestOptions)) ?? Data("{}".utf8)
        let reply = await sendSetTunEnabled(link, enabled: enabled, options: optionsData)
        let result = reply.daemonResult
        guard result == .ok else {
            let message: String? = reply.detail.flatMap { detailText in
                result == .startFailed ? "\(result.message)（\(detailText)）" : nil
            }
            // 切换失败时保留正在运行的守护进程会话与核心，不销毁 connection。
            throw record(result, stage: .coreStart, detailCode: reply.detail ?? reply.stage, customMessage: message)
        }
        isTunActive = enabled
        activeDeviceName = enabled ? (reply.deviceName ?? "utun") : nil
        if let port = reply.boundPort, port > 0 {
            activeMixedPort = port
        }
        issue = nil
        detail = nil
    }

    func stop() async {
        // 仅在存在活动连接或内核正在运行时发送 XPC stop，避免无谓建连导致断开等待超时。
        if connection != nil || isCoreRunning {
            let link = connection ?? makeConnection()
            if let link {
                if connection == nil { link.resume() }
                await sendStop(link)
                if connection == nil { link.invalidate() }
            }
        }
        await tearDownConnection()
        issue = nil
        detail = nil
    }

    func report() async throws -> ProviderReport {
        guard let session else { throw TunnelControlError.providerUnreachable }
        return session
    }

    func control(_ request: CoreControlRequest, session: ProviderReport) async throws -> CoreControlReply {
        guard let routing, self.session == session else { throw CoreControlFailure.notRunning }
        let reply = try await Task.detached { try routing.control(request) }.value
        guard self.session == session else { throw CoreControlFailure.notRunning }
        return reply
    }

    // MARK: - 内部实现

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

    private func registerDaemonIfNeeded() async throws {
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
                try? await Task.sleep(for: .milliseconds(200))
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
                throw record(.daemonUnavailable, stage: .authorization, errorDomain: lastError?.domain,
                             errorCode: lastError?.code, detailCode: "notInApplications_\(statusName)",
                             customMessage: "当前应用未从「应用程序」启动（macOS 特权 TUN 服务要求安装到 /Applications）。请将新版 Velune.app 覆盖到「应用程序」后重新启动。")
            }
            throw record(.daemonUnavailable, stage: .authorization, errorDomain: lastError?.domain,
                         errorCode: lastError?.code, detailCode: "register_\(statusName)",
                         customMessage: "TUN 后台服务未启用（状态：\(statusName)）。请在「系统设置 → 通用 → 登录项与扩展」允许微澜后台服务后重试。")
        }
    }

    private func makeConnection() -> NSXPCConnection? {
        // 系统级 LaunchDaemon 必须使用 .privileged 选项连接到全局 Mach 服务命名空间。
        let link = NSXPCConnection(machServiceName: TunIPC.name, options: .privileged)
        link.remoteObjectInterface = TunIPC.makeInterface()
        link.setCodeSigningRequirement(ProxyIPC.requirement(TunIPC.daemonIdentifier))
        return link
    }

    private func inspectViaTransientXPC() async -> (report: TunDaemonInspection?, error: NSError?) {
        guard let link = makeConnection() else {
            return (nil, NSError(domain: "VeluneTun", code: -1, userInfo: nil))
        }
        link.resume()
        defer { link.invalidate() }
        let (data, xpcError) = await withCheckedContinuation { continuation in
            let gate = TunDataReplyGate(continuation)
            TunXPCInvoker.invokeInspect(on: link, gate: gate)
        }
        guard let data else { return (nil, xpcError) }
        guard let report = try? JSONDecoder().decode(TunDaemonInspection.self, from: data) else {
            return (nil, NSError(domain: "VeluneTun", code: -4, userInfo: nil))
        }
        return (report, nil)
    }

    private func sendStart(
        _ link: NSXPCConnection,
        yaml: Data,
        metadata: Data,
        handles: [FileHandle],
        options: Data
    ) async -> TunOperationReply {
        let (data, xpcError) = await withCheckedContinuation { continuation in
            let gate = TunDataReplyGate(continuation)
            TunXPCInvoker.invokeStart(on: link, yaml: yaml, metadata: metadata, handles: handles, options: options, gate: gate)
        }
        guard let data, let reply = try? JSONDecoder().decode(TunOperationReply.self, from: data) else {
            let detail = xpcError.map { "xpcStart_\($0.code)" } ?? "xpcDecodeOrTimeout"
            return TunOperationReply(result: .daemonUnavailable, stage: detail)
        }
        return reply
    }

    private func sendSetTunEnabled(_ link: NSXPCConnection, enabled: Bool, options: Data) async -> TunOperationReply {
        let (data, xpcError) = await withCheckedContinuation { continuation in
            let gate = TunDataReplyGate(continuation)
            TunXPCInvoker.invokeSetTunEnabled(on: link, enabled: enabled, options: options, gate: gate)
        }
        guard let data, let reply = try? JSONDecoder().decode(TunOperationReply.self, from: data) else {
            let detail = xpcError.map { "xpcSetTun_\($0.code)" } ?? "xpcDecodeOrTimeout"
            return TunOperationReply(result: .daemonUnavailable, stage: detail)
        }
        return reply
    }

    private func sendStop(_ link: NSXPCConnection) async {
        _ = await withCheckedContinuation { continuation in
            let gate = TunDataReplyGate(continuation)
            TunXPCInvoker.invokeStop(on: link, gate: gate)
        }
    }

    private func daemonLost(_ attempt: UUID) async {
        guard generation == attempt else { return }
        _ = record(.daemonUnavailable, stage: .sessionConfirm, detailCode: "daemonLost")
        await tearDownConnection()
        await onUnexpectedDisconnect?()
    }

    private func tearDownConnection() async {
        generation = UUID()
        connection?.invalidate()
        connection = nil
        let previous = routing
        routing = nil
        session = nil
        activeDeviceName = nil
        activeMixedPort = nil
        isCoreRunning = false
        isTunActive = false
        previous?.stop()
    }

    private func record(
        _ failure: TunDaemonResult,
        stage: AttemptStage,
        errorDomain: String? = nil,
        errorCode: Int? = nil,
        detailCode: String? = nil,
        customMessage: String? = nil
    ) -> TunDaemonResult {
        issue = failure
        let recovery: FailureRecoveryAction
        switch failure {
        case .approvalRequired, .daemonUnavailable, .permissionDenied:
            recovery = .openLoginItemsSettings
        case .resourceValidationFailed, .invalidConfiguration:
            recovery = .retryResources
        default:
            recovery = .retryConnect
        }
        detail = TunnelFailureDetail(
            kind: failure.code,
            stage: stage,
            errorDomain: errorDomain ?? "VeluneTun",
            errorCode: errorCode ?? failure.rawValue,
            detailCode: detailCode ?? failure.code,
            recoveryAction: recovery,
            userMessage: customMessage ?? failure.message
        )
        return failure
    }

    private func appendTiming(_ attemptID: UUID, _ stage: AttemptStage, start: Int64, succeeded: Bool,
                              detailCode: String? = nil) {
        var list = timingsByAttempt[attemptID] ?? []
        list.append(StageTiming(
            stage: stage,
            startedAtMonotonicMs: start,
            endedAtMonotonicMs: monotonicMs(),
            succeeded: succeeded,
            detailCode: detailCode
        ))
        timingsByAttempt[attemptID] = list
    }

    private func monotonicMs() -> Int64 {
        Int64(ProcessInfo.processInfo.systemUptime * 1000)
    }
}
#endif
