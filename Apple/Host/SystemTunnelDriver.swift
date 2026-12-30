import Foundation
import NetworkExtension

/// 在非隔离上下文中调用 sendProviderMessage，避免 Swift 6 将 Objective-C 回调
/// 隐式标记为 @MainActor 而在后台队列触发断言崩溃。
private enum TunnelMessageInvoker {
    static func send(_ encoded: Data, via session: NETunnelProviderSession, gate: ProviderReplyGate) {
        do {
            try session.sendProviderMessage(encoded) { content in
                guard let content, content.count <= TunnelMessageCodec.maximumBytes else {
                    gate.finish(.failure(TunnelControlError.providerUnreachable))
                    return
                }
                gate.finish(.success(content))
            }
        } catch {
            gate.finish(.failure(TunnelControlError.providerUnreachable))
        }
    }
}

@MainActor final class SystemTunnelDriver: TunnelDriving, CoreControlling {
    private static let keepAliveOnDemandKey = "velune.ios.keepAliveOnDemand"

    private var manager: NETunnelProviderManager?
    private var detail: TunnelFailureDetail?
    private var timingsByAttempt: [UUID: [StageTiming]] = [:]
    private var currentAttemptID: UUID?
    private var lastLoggedStatus: SystemTunnelStatus?

    private static var preferencesStore: UserDefaults {
        UserDefaults(suiteName: TunnelIdentifiers.appGroup) ?? .standard
    }

    private static func recordHostEvent(_ event: String, detail: String? = nil) {
        #if !targetEnvironment(simulator)
        guard let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: TunnelIdentifiers.appGroup) else { return }
        TunnelLifecycleJournal.append(TunnelLifecycleEvent(source: "host", event: event, detail: detail), in: container)
        #endif
    }

    /// 是否在连接时启用系统级 On-Demand 自动重连；默认关闭，避免异常退出时系统反复拉起形成死循环。
    var keepAliveOnDemandEnabled: Bool {
        get {
            let store = Self.preferencesStore
            guard store.object(forKey: Self.keepAliveOnDemandKey) != nil else { return false }
            return store.bool(forKey: Self.keepAliveOnDemandKey)
        }
        set {
            Self.preferencesStore.set(newValue, forKey: Self.keepAliveOnDemandKey)
        }
    }

    var targetKind: ConnectionTarget {
        #if os(macOS)
        return .macTunnel
        #else
        return .iosTunnel
        #endif
    }

    var lastFailureDetail: TunnelFailureDetail? { detail }

    func attemptStageTimings(for attemptID: UUID) -> [StageTiming] {
        var timings = timingsByAttempt[attemptID] ?? []
        if let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: TunnelIdentifiers.appGroup),
           let revision = lastRevisionByAttempt[attemptID],
           let trace = TunnelStartupTrace.read(in: container, revision: revision, attemptID: attemptID),
           let extStages = trace.stages {
            timings.append(contentsOf: extStages)
        }
        return timings
    }

    func lastReportedStage(for identity: TunnelIdentity, attemptID: UUID?) -> AttemptStage? {
        guard let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: TunnelIdentifiers.appGroup),
              let trace = TunnelStartupTrace.read(in: container, revision: identity.revisionID, attemptID: attemptID) else {
            return detail?.stage
        }
        return trace.stage.attemptStage
    }

    private var lastRevisionByAttempt: [UUID: UUID] = [:]

    /// 系统 VPN 配置变更时清空缓存并记录脱敏事件。
    func invalidateCachedManager() {
        Self.recordHostEvent("host_config_change", detail: "status=\(manager.map { Self.status($0.connection.status).rawValue } ?? "none")")
        manager = nil
    }

    func currentStatus() async throws -> SystemTunnelStatus {
        #if targetEnvironment(simulator)
        throw TunnelControlError.unsupportedEnvironment
        #else
        let manager = try await existingManager()
        let status = Self.status(manager?.connection.status ?? .invalid)
        if lastLoggedStatus != status {
            lastLoggedStatus = status
            let onDemand = manager?.isOnDemandEnabled ?? false
            Self.recordHostEvent("host_status", detail: "status=\(status.rawValue) onDemand=\(onDemand ? 1 : 0)")
        }
        return status
        #endif
    }

    func configure() async throws {
        detail = nil
        #if targetEnvironment(simulator)
        throw TunnelControlError.unsupportedEnvironment
        #else
        let manager = try await existingManager() ?? NETunnelProviderManager()
        guard !Self.status(manager.connection.status).isActive else { throw TunnelControlError.busy }
        let desiredOnDemand = keepAliveOnDemandEnabled
        let hasConnectRule = (manager.onDemandRules?.count == 1) && (manager.onDemandRules?.first is NEOnDemandRuleConnect)
        let onDemandMatches = manager.isOnDemandEnabled == desiredOnDemand
            && (desiredOnDemand ? hasConnectRule : (manager.onDemandRules?.isEmpty ?? true))
        if manager.isEnabled,
           let current = manager.protocolConfiguration as? NETunnelProviderProtocol,
           current.providerBundleIdentifier == TunnelIdentifiers.providerBundleID,
           current.providerConfiguration?["appGroup"] as? String == TunnelIdentifiers.appGroup,
           current.serverAddress == "Velune", !current.disconnectOnSleep, onDemandMatches {
            self.manager = manager
            Self.recordHostEvent("host_configure", detail: "reused onDemand=\(desiredOnDemand ? 1 : 0)")
            return
        }
        let configuration = NETunnelProviderProtocol()
        configuration.providerBundleIdentifier = TunnelIdentifiers.providerBundleID
        configuration.serverAddress = "Velune"
        configuration.providerConfiguration = ["appGroup": TunnelIdentifiers.appGroup]
        configuration.disconnectOnSleep = false
        manager.protocolConfiguration = configuration
        manager.localizedDescription = "Velune"
        manager.isEnabled = true
        if desiredOnDemand {
            let rule = NEOnDemandRuleConnect()
            rule.interfaceTypeMatch = .any
            manager.onDemandRules = [rule]
            manager.isOnDemandEnabled = true
        } else {
            manager.isOnDemandEnabled = false
            manager.onDemandRules = nil
        }
        Self.recordHostEvent("host_configure", detail: "save onDemand=\(desiredOnDemand ? 1 : 0)")
        do {
            try await manager.saveToPreferences()
        } catch {
            let ns = error as NSError
            self.manager = nil
            detail = TunnelFailureDetail(
                kind: TunnelControlError.preferencesUnavailable.code,
                stage: .authorization,
                errorDomain: ns.domain,
                errorCode: ns.code,
                detailCode: "savePreferencesFailed",
                recoveryAction: .openVPNSettings,
                userMessage: "无法保存 VPN 配置，请在系统提示或「设置 → VPN」中允许 Velune。"
            )
            throw TunnelControlError.preferencesUnavailable
        }
        do {
            try await manager.loadFromPreferences()
        } catch {
            let ns = error as NSError
            self.manager = nil
            detail = TunnelFailureDetail(
                kind: TunnelControlError.preferencesUnavailable.code,
                stage: .authorization,
                errorDomain: ns.domain,
                errorCode: ns.code,
                detailCode: "reloadPreferencesFailed",
                recoveryAction: .openVPNSettings,
                userMessage: "已请求保存 VPN 配置，但重新读取失败。请稍后重试。"
            )
            throw TunnelControlError.preferencesUnavailable
        }
        self.manager = manager
        #endif
    }

    func start(_ identity: TunnelIdentity) async throws {
        try await start(identity, attemptID: UUID())
    }

    func start(_ identity: TunnelIdentity, attemptID: UUID) async throws {
        currentAttemptID = attemptID
        lastRevisionByAttempt[attemptID] = identity.revisionID
        timingsByAttempt[attemptID] = []
        guard let session = manager?.connection as? NETunnelProviderSession else {
            detail = TunnelFailureDetail(
                kind: TunnelControlError.preferencesUnavailable.code,
                stage: .extensionLaunch,
                detailCode: "sessionMissing",
                recoveryAction: .openVPNSettings,
                userMessage: "未找到可用的 VPN 会话，请重试连接。"
            )
            throw TunnelControlError.preferencesUnavailable
        }
        let begin = Int64(ProcessInfo.processInfo.systemUptime * 1000)
        Self.recordHostEvent("host_start", detail: "onDemand=\(manager?.isOnDemandEnabled == true ? 1 : 0)")
        do {
            try session.startTunnel(options: [
                "profileID": identity.profileID.uuidString as NSString,
                "revisionID": identity.revisionID.uuidString as NSString,
                "attemptID": attemptID.uuidString as NSString
            ])
            timingsByAttempt[attemptID, default: []].append(
                StageTiming(stage: .extensionLaunch, startedAtMonotonicMs: begin,
                            endedAtMonotonicMs: Int64(ProcessInfo.processInfo.systemUptime * 1000), succeeded: true)
            )
        } catch {
            let ns = error as NSError
            timingsByAttempt[attemptID, default: []].append(
                StageTiming(stage: .extensionLaunch, startedAtMonotonicMs: begin,
                            endedAtMonotonicMs: Int64(ProcessInfo.processInfo.systemUptime * 1000),
                            succeeded: false, errorDomain: ns.domain, errorCode: ns.code, detailCode: "startTunnelFailed")
            )
            detail = TunnelFailureDetail(
                kind: TunnelControlError.startFailed.code,
                stage: .extensionLaunch,
                errorDomain: ns.domain,
                errorCode: ns.code,
                detailCode: "startTunnelFailed",
                recoveryAction: .openVPNSettings,
                userMessage: "未能启动隧道扩展，请检查系统 VPN 授权与网络后重试。"
            )
            throw TunnelControlError.startFailed
        }
    }

    /// 启动时清理上一版本可能残留的 On-Demand 规则，防止系统反复自动拉起已异常退出的扩展。
    func cleanupStaleOnDemandIfNeeded() async {
        #if !targetEnvironment(simulator)
        guard !keepAliveOnDemandEnabled else { return }
        guard let existing = try? await existingManager() else { return }
        let hasStaleOnDemand = existing.isOnDemandEnabled || !(existing.onDemandRules?.isEmpty ?? true)
        guard hasStaleOnDemand else { return }
        let status = Self.status(existing.connection.status)
        Self.recordHostEvent("host_configure", detail: "cleanupStaleOnDemand status=\(status.rawValue)")
        existing.isOnDemandEnabled = false
        existing.onDemandRules = nil
        do {
            try await existing.saveToPreferences()
            try await existing.loadFromPreferences()
            manager = existing
        } catch {
            manager = nil
        }
        #endif
    }

    func stop() async {
        #if !targetEnvironment(simulator)
        let existing = try? await existingManager()
        Self.recordHostEvent("host_stop", detail: "onDemand=\(existing?.isOnDemandEnabled == true ? 1 : 0)")
        if let existing, existing.isOnDemandEnabled || !(existing.onDemandRules?.isEmpty ?? true) {
            existing.isOnDemandEnabled = false
            existing.onDemandRules = nil
            try? await existing.saveToPreferences()
            try? await existing.loadFromPreferences()
            self.manager = existing
        }
        (existing?.connection as? NETunnelProviderSession)?.stopTunnel()
        #endif
    }

    func report() async throws -> ProviderReport {
        do {
            return try await exchange(TunnelRequest(), timeoutSeconds: 5).report
        } catch TunnelControlError.providerUnreachable {
            // 扩展刚从休眠唤醒时可能出现瞬时 IPC 抖动，短暂退避后自动重试一次再上报失败。
            guard let session = manager?.connection as? NETunnelProviderSession,
                  session.status == .connected else {
                throw TunnelControlError.providerUnreachable
            }
            try await Task.sleep(for: .milliseconds(400))
            return try await exchange(TunnelRequest(), timeoutSeconds: 5).report
        }
    }

    func control(_ request: CoreControlRequest, session: ProviderReport) async throws -> CoreControlReply {
        _ = try CoreControlCodec.encode(request)
        guard session.isReady else { throw CoreControlFailure.notRunning }
        let envelope = TunnelRequest(command: .control, sessionID: session.sessionID, identity: session.identity, control: request)
        let reply = try await exchange(envelope, timeoutSeconds: request.command == .delay ? 12 : 3)
        if let failure = reply.failure {
            throw failure == .busy ? CoreControlFailure.busy : CoreControlFailure.notRunning
        }
        guard let control = reply.control else { throw TunnelMessageError.invalidMessage }
        try control.validate(for: request)
        return control
    }

    private func exchange(_ request: TunnelRequest, timeoutSeconds: Double) async throws -> TunnelReply {
        try Task.checkCancellation()
        guard let session = manager?.connection as? NETunnelProviderSession,
              session.status == .connected else {
            detail = TunnelFailureDetail(
                kind: TunnelControlError.providerUnreachable.code,
                stage: .sessionConfirm,
                detailCode: "sessionNotConnected",
                recoveryAction: .retryConnect,
                userMessage: "隧道尚未处于已连接状态，无法联系扩展。"
            )
            throw TunnelControlError.providerUnreachable
        }
        let encoded = try TunnelMessageCodec.encode(request)
        let gate = ProviderReplyGate()
        let timeout = Task {
            do { try await Task.sleep(for: .seconds(timeoutSeconds)) }
            catch { return }
            gate.finish(.failure(TunnelControlError.providerUnreachable))
        }
        defer { timeout.cancel() }
        let response: Data = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                gate.install(continuation)
                if Task.isCancelled {
                    gate.finish(.failure(CancellationError()))
                    return
                }
                TunnelMessageInvoker.send(encoded, via: session, gate: gate)
            }
        } onCancel: { gate.finish(.failure(CancellationError())) }
        return try TunnelMessageCodec.reply(from: response, matching: request)
    }

    private func existingManager() async throws -> NETunnelProviderManager? {
        if let manager { return manager }
        let managers: [NETunnelProviderManager]
        do { managers = try await NETunnelProviderManager.loadAllFromPreferences() }
        catch {
            let ns = error as NSError
            detail = TunnelFailureDetail(
                kind: TunnelControlError.preferencesUnavailable.code,
                stage: .authorization,
                errorDomain: ns.domain,
                errorCode: ns.code,
                detailCode: "loadAllPreferencesFailed",
                recoveryAction: .openVPNSettings,
                userMessage: "无法读取系统 VPN 配置，请检查系统设置中的 VPN 授权。"
            )
            throw TunnelControlError.preferencesUnavailable
        }
        let matching = managers.filter {
            ($0.protocolConfiguration as? NETunnelProviderProtocol)?.providerBundleIdentifier == TunnelIdentifiers.providerBundleID
        }
        guard matching.count <= 1 else {
            detail = TunnelFailureDetail(
                kind: TunnelControlError.preferencesUnavailable.code,
                stage: .preflightConflict,
                errorDomain: "VeluneTunnel",
                errorCode: matching.count,
                detailCode: "multipleVPNConfigurations",
                recoveryAction: .openVPNSettings,
                userMessage: "检测到多份 Velune VPN 配置冲突，请在「设置 → VPN」中仅保留一份后重试。"
            )
            throw TunnelControlError.preferencesUnavailable
        }
        manager = matching.first
        return manager
    }

    private static func status(_ status: NEVPNStatus) -> SystemTunnelStatus {
        switch status {
        case .invalid: return .invalid
        case .disconnected: return .disconnected
        case .connecting: return .connecting
        case .connected: return .connected
        case .reasserting: return .reasserting
        case .disconnecting: return .disconnecting
        @unknown default: return .invalid
        }
    }
}

private final class ProviderReplyGate: @unchecked Sendable {
    private let lock = NSLock()
    private var result: Result<Data, any Error>?
    private var continuation: CheckedContinuation<Data, any Error>?

    func install(_ continuation: CheckedContinuation<Data, any Error>) {
        let previous = lock.withLock { () -> Result<Data, any Error>? in
            if let result { return result }
            self.continuation = continuation
            return nil as Result<Data, any Error>?
        }
        if let previous { continuation.resume(with: previous) }
    }

    func finish(_ result: Result<Data, any Error>) {
        let previous = lock.withLock {
            guard self.result == nil else { return nil as CheckedContinuation<Data, any Error>? }
            self.result = result
            let previous = continuation
            continuation = nil
            return previous
        }
        previous?.resume(with: result)
    }
}
