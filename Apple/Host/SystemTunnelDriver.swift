import Foundation
import NetworkExtension

@MainActor final class SystemTunnelDriver: TunnelDriving, CoreControlling {
    private var manager: NETunnelProviderManager?
    private var detail: TunnelFailureDetail?
    private var timingsByAttempt: [UUID: [StageTiming]] = [:]
    private var currentAttemptID: UUID?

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

    /// 系统 VPN 配置变更时清空缓存，下次读取自动重新加载一次。
    func invalidateCachedManager() {
        manager = nil
    }

    func currentStatus() async throws -> SystemTunnelStatus {
        #if targetEnvironment(simulator)
        throw TunnelControlError.unsupportedEnvironment
        #else
        let manager = try await existingManager()
        return Self.status(manager?.connection.status ?? .invalid)
        #endif
    }

    func configure() async throws {
        detail = nil
        #if targetEnvironment(simulator)
        throw TunnelControlError.unsupportedEnvironment
        #else
        let manager = try await existingManager() ?? NETunnelProviderManager()
        guard !Self.status(manager.connection.status).isActive else { throw TunnelControlError.busy }
        if manager.isEnabled,
           let current = manager.protocolConfiguration as? NETunnelProviderProtocol,
           current.providerBundleIdentifier == TunnelIdentifiers.providerBundleID,
           current.providerConfiguration?["appGroup"] as? String == TunnelIdentifiers.appGroup,
           current.serverAddress == "Velune", !current.disconnectOnSleep, !manager.isOnDemandEnabled {
            self.manager = manager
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
        manager.isOnDemandEnabled = false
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

    func stop() async {
        #if !targetEnvironment(simulator)
        let existing = try? await existingManager()
        (existing?.connection as? NETunnelProviderSession)?.stopTunnel()
        #endif
    }

    func report() async throws -> ProviderReport {
        try await exchange(TunnelRequest(), timeoutSeconds: 3).report
    }

    func control(_ request: CoreControlRequest, session: ProviderReport) async throws -> CoreControlReply {
        _ = try CoreControlCodec.encode(request)
        guard session.isReady else { throw CoreControlFailure.notRunning }
        let envelope = TunnelRequest(command: .control, sessionID: session.sessionID, identity: session.identity, control: request)
        let reply = try await exchange(envelope, timeoutSeconds: request.command == .delay ? 6 : 3)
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
                do {
                    try Task.checkCancellation()
                    try session.sendProviderMessage(encoded) { content in
                        guard let content, content.count <= TunnelMessageCodec.maximumBytes else {
                            gate.finish(.failure(TunnelControlError.providerUnreachable))
                            return
                        }
                        gate.finish(.success(content))
                    }
                } catch { gate.finish(.failure(TunnelControlError.providerUnreachable)) }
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
