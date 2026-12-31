import Foundation
import Observation

public enum SystemTunnelStatus: String, Sendable {
    case invalid, disconnected, connecting, connected, reasserting, disconnecting

    public var isActive: Bool { self != .invalid && self != .disconnected }
}

public enum ConnectionPhase: String, Sendable {
    case unconfigured, preparing, starting, connecting, verifying, connected
    case reasserting, disconnecting, disconnected, unavailable, failed
}

public enum TunnelControlError: Error, Equatable {
    case busy, unsupportedEnvironment, providerUnreachable, providerMismatch
    case preferencesUnavailable, startFailed, preparationFailed, extensionApprovalRequired

    public var code: String {
        switch self {
        case .busy: return "busy"
        case .unsupportedEnvironment: return "unsupportedEnvironment"
        case .providerUnreachable: return "providerUnreachable"
        case .providerMismatch: return "providerMismatch"
        case .preferencesUnavailable: return "preferencesUnavailable"
        case .startFailed: return "startFailed"
        case .preparationFailed: return "preparationFailed"
        case .extensionApprovalRequired: return "extensionApprovalRequired"
        }
    }
}

@MainActor public protocol TunnelDriving: AnyObject {
    var targetKind: ConnectionTarget { get }
    var lastFailureDetail: TunnelFailureDetail? { get }
    func currentStatus() async throws -> SystemTunnelStatus
    func configure() async throws
    func start(_ identity: TunnelIdentity) async throws
    func start(_ identity: TunnelIdentity, attemptID: UUID) async throws
    func stop() async
    func report() async throws -> ProviderReport
    func attemptStageTimings(for attemptID: UUID) -> [StageTiming]
    func lastReportedStage(for identity: TunnelIdentity, attemptID: UUID?) -> AttemptStage?
}

public extension TunnelDriving {
    var targetKind: ConnectionTarget { .iosTunnel }
    var lastFailureDetail: TunnelFailureDetail? { nil }
    func start(_ identity: TunnelIdentity, attemptID: UUID) async throws {
        try await start(identity)
    }
    func attemptStageTimings(for attemptID: UUID) -> [StageTiming] { [] }
    func lastReportedStage(for identity: TunnelIdentity, attemptID: UUID?) -> AttemptStage? { nil }
}

// 系统状态是连接事实；扩展或代理驱动还需回报本次会话，按钮动作不会直接生成“已连接”。
@MainActor @Observable public final class TunnelController {
    public private(set) var phase: ConnectionPhase = .unconfigured
    public private(set) var systemStatus: SystemTunnelStatus = .invalid
    public private(set) var activeIdentity: TunnelIdentity?
    public private(set) var confirmedSession: ProviderReport?
    public private(set) var confirmedGoodIdentity: TunnelIdentity?
    public private(set) var failure: TunnelControlError?
    public private(set) var failureDetail: TunnelFailureDetail?
    public private(set) var currentAttemptID: UUID?
    public private(set) var lastAttempt: ConnectionAttemptRecord?

    /// 会话与系统状态确认一致时回调（用于提交“上次确认可用”快照与回收旧目录）。
    @ObservationIgnored public var onSessionConfirmed: (@MainActor (TunnelIdentity, UUID) async -> Void)?
    /// 每次连接尝试结束时回调（覆盖立即失败、取消与 refresh() 中的延迟失败/超时）。
    @ObservationIgnored public var onAttemptFinished: (@MainActor (TunnelIdentity?, Bool) async -> Void)?

    @ObservationIgnored private let driver: any TunnelDriving
    @ObservationIgnored private var pending: UUID?
    @ObservationIgnored private var desiredRequest: UUID?
    @ObservationIgnored private var expectedIdentity: TunnelIdentity?
    @ObservationIgnored private var pendingAttemptID: UUID?
    @ObservationIgnored private var attemptContext = ConnectionAttemptContext()
    @ObservationIgnored private var attemptStartedWallMs: Int64 = 0
    @ObservationIgnored private var attemptStages: [StageTiming] = []
    @ObservationIgnored private var attemptLastConfirmed: AttemptStage?
    @ObservationIgnored private var attemptFirstFailure: TunnelFailureDetail?
    @ObservationIgnored private var attemptFinalized = true
    @ObservationIgnored private var attemptAuthorizationRequired = false
    @ObservationIgnored private let now: @MainActor () -> TimeInterval
    @ObservationIgnored private let startTimeout: TimeInterval
    @ObservationIgnored private var startDeadline: TimeInterval?
    @ObservationIgnored private var disconnectDeadline: TimeInterval?
    @ObservationIgnored private var observedStart = false
    @ObservationIgnored private var refreshSequence: UInt64 = 0
    @ObservationIgnored private var consecutiveReportFailures = 0

    public init(driver: any TunnelDriving, startTimeout: TimeInterval = 30,
                now: @escaping @MainActor () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.driver = driver
        self.startTimeout = min(max(startTimeout, 1), 120)
        self.now = now
    }

    public var canConnect: Bool { pending == nil && startDeadline == nil && !systemStatus.isActive && [.unconfigured, .disconnected, .failed].contains(phase) }
    public var canDisconnect: Bool { pending != nil || startDeadline != nil || systemStatus.isActive }

    public func connect(prepare: @MainActor () async throws -> TunnelIdentity) async throws {
        try await connect(context: ConnectionAttemptContext(), prepare: prepare)
    }

    public func connect(context: ConnectionAttemptContext, prepare: @MainActor () async throws -> TunnelIdentity) async throws {
        guard canConnect else { throw TunnelControlError.busy }
        let token = UUID()
        let attemptID = UUID()
        pending = token
        refreshSequence &+= 1
        desiredRequest = token
        currentAttemptID = attemptID
        pendingAttemptID = attemptID
        attemptContext = context
        attemptStartedWallMs = Int64(Date().timeIntervalSince1970 * 1000)
        attemptStages = []
        attemptLastConfirmed = nil
        attemptFirstFailure = nil
        attemptFinalized = false
        attemptAuthorizationRequired = context.authorizationRequired
        confirmedSession = nil
        disconnectDeadline = nil
        failure = nil
        failureDetail = nil
        phase = .preparing

        var startIssued = false
        var preparedIdentity: TunnelIdentity?
        defer {
            pending = nil
            if desiredRequest == nil && !systemStatus.isActive {
                phase = .disconnected
            }
        }
        do {
            let observed = try await driver.currentStatus()
            try requireCurrent(token)
            systemStatus = observed
            guard !observed.isActive else {
                apply(observed)
                throw TunnelControlError.busy
            }

            let resolveStart = monotonicMs()
            let identity = try await prepare()
            recordStage(.resolveVersion, start: resolveStart, succeeded: true)
            preparedIdentity = identity
            attemptLastConfirmed = .resolveVersion
            try requireCurrent(token)

            phase = .starting
            let authStart = monotonicMs()
            do {
                try await driver.configure()
                recordStage(.authorization, start: authStart, succeeded: true)
            } catch {
                if let detail = driver.lastFailureDetail {
                    recordStage(.authorization, start: authStart, succeeded: false,
                                errorDomain: detail.errorDomain, errorCode: detail.errorCode, detailCode: detail.detailCode)
                    if detail.recoveryAction == .openLoginItemsSettings || detail.recoveryAction == .openVPNSettings {
                        attemptAuthorizationRequired = true
                    }
                } else {
                    recordStage(.authorization, start: authStart, succeeded: false,
                                errorDomain: nil, errorCode: nil, detailCode: (error as? TunnelControlError)?.code)
                }
                throw error
            }
            try requireCurrent(token)

            expectedIdentity = identity
            startIssued = true
            observedStart = false
            let startBegin = monotonicMs()
            do {
                try await driver.start(identity, attemptID: attemptID)
                recordStage(.extensionLaunch, start: startBegin, succeeded: true)
            } catch {
                let detail = driver.lastFailureDetail
                recordStage(.extensionLaunch, start: startBegin, succeeded: false,
                            errorDomain: detail?.errorDomain, errorCode: detail?.errorCode, detailCode: detail?.detailCode)
                throw error
            }
            try requireCurrent(token)

            // 首次系统授权可能耗时，驱动接受启动后才开始等待连接确认。
            startDeadline = now() + startTimeout
            phase = .connecting
            await refresh()
        } catch {
            let cancelled = error is CancellationError || desiredRequest != token
            let initialError = (error as? TunnelControlError) ?? (startIssued ? .startFailed : .preparationFailed)
            if !cancelled {
                let captured = captureFailureDetail(
                    fallbackKind: initialError,
                    stage: startIssued ? .extensionLaunch : (preparedIdentity == nil ? .resolveVersion : .authorization),
                    underlyingError: error
                )
                if attemptFirstFailure == nil {
                    attemptFirstFailure = captured
                }
            }
            if cancelled {
                if startIssued { await driver.stop() }
                desiredRequest = nil
                startDeadline = nil
                expectedIdentity = nil
                systemStatus = (try? await driver.currentStatus()) ?? systemStatus
                phase = systemStatus.isActive ? .disconnecting : .disconnected
                finalizeAttempt(attemptID: attemptID, identity: preparedIdentity, sessionID: nil, succeeded: false, cleanupResult: "cancelled")
                await onAttemptFinished?(preparedIdentity, false)
                throw CancellationError()
            }
            if startIssued {
                await driver.stop()
                startDeadline = nil
                expectedIdentity = nil
                systemStatus = (try? await driver.currentStatus()) ?? systemStatus
            }
            failure = initialError
            failureDetail = attemptFirstFailure
            if failure != .busy {
                phase = failure == .unsupportedEnvironment ? .unavailable : .failed
            }
            finalizeAttempt(attemptID: attemptID, identity: preparedIdentity, sessionID: nil, succeeded: false,
                            cleanupResult: startIssued ? "stopped_after_start_failure" : "aborted_before_start")
            await onAttemptFinished?(preparedIdentity, false)
            throw error
        }
    }

    public func disconnect() async {
        let interruptedIdentity = expectedIdentity ?? activeIdentity
        let interruptedAttempt = pendingAttemptID
        desiredRequest = nil
        confirmedSession = nil
        startDeadline = nil
        expectedIdentity = nil
        refreshSequence &+= 1
        failure = nil
        failureDetail = nil
        disconnectDeadline = now() + 8
        phase = .disconnecting
        await driver.stop()
        if let driverIssue = driver.lastFailureDetail, driverIssue.recoveryAction == .retryRestoreProxy {
            disconnectDeadline = nil
            failure = .startFailed
            failureDetail = driverIssue
            phase = .failed
            if let interruptedAttempt, !attemptFinalized {
                finalizeAttempt(attemptID: interruptedAttempt, identity: interruptedIdentity, sessionID: nil,
                                succeeded: false, cleanupResult: "restore_failed")
            }
            return
        }
        let status = (try? await driver.currentStatus()) ?? systemStatus
        systemStatus = status
        activeIdentity = nil
        if !status.isActive {
            disconnectDeadline = nil
            if pending == nil { apply(status) }
        } else {
            // 异步 stopTunnel() 返回前系统状态仍可能短暂为 .connected，保持 .disconnecting 避免回弹至 .verifying。
            phase = .disconnecting
            confirmedSession = nil
        }
        if let interruptedAttempt, !attemptFinalized {
            finalizeAttempt(attemptID: interruptedAttempt, identity: interruptedIdentity, sessionID: nil,
                            succeeded: false, cleanupResult: "disconnected")
            await onAttemptFinished?(interruptedIdentity, false)
        }
    }

    public func refresh() async {
        refreshSequence &+= 1
        let sequence = refreshSequence
        do {
            let status = try await driver.currentStatus()
            guard sequence == refreshSequence else { return }
            systemStatus = status
            if pending != nil && [.preparing, .starting, .disconnecting].contains(phase) { return }
            if let deadline = disconnectDeadline {
                if !status.isActive {
                    disconnectDeadline = nil
                    activeIdentity = nil
                    confirmedSession = nil
                    apply(status)
                    return
                }
                if now() < deadline {
                    phase = .disconnecting
                    confirmedSession = nil
                    return
                }
                // 超出宽限时间后放行常规对账，避免极端场景永久停留在“正在断开”。
                disconnectDeadline = nil
            }
            // 系统接受启动请求后可能先报未连接。已观察到连接过程后再退回空闲，属于启动失败。
            if let deadline = startDeadline {
                if status.isActive { observedStart = true }
                if now() >= deadline || (!status.isActive && observedStart) {
                    let failedIdentity = expectedIdentity
                    let failedAttempt = pendingAttemptID
                    let reasonDetail = captureFailureDetail(
                        fallbackKind: .startFailed,
                        stage: failedIdentity.flatMap { driver.lastReportedStage(for: $0, attemptID: failedAttempt) } ?? .sessionConfirm
                    )
                    if attemptFirstFailure == nil {
                        attemptFirstFailure = reasonDetail
                    }
                    startDeadline = nil
                    expectedIdentity = nil
                    confirmedSession = nil
                    activeIdentity = nil
                    failure = .startFailed
                    failureDetail = attemptFirstFailure
                    phase = .failed
                    if status.isActive || !observedStart { await driver.stop() }
                    if let failedAttempt, !attemptFinalized {
                        let timedOut = now() >= deadline
                        finalizeAttempt(attemptID: failedAttempt, identity: failedIdentity, sessionID: nil,
                                        succeeded: false, cleanupResult: timedOut ? "confirm_timeout" : "provider_exited")
                    }
                    await onAttemptFinished?(failedIdentity, false)
                    return
                }
                if !status.isActive { phase = .connecting; return }
            } else if !status.isActive, phase == .failed, failure != nil {
                activeIdentity = nil
                confirmedSession = nil
                return
            }
            apply(status)
            guard status == .connected else {
                consecutiveReportFailures = 0
                return
            }
            let confirmStart = monotonicMs()
            let report = try await driver.report()
            guard sequence == refreshSequence, systemStatus == .connected else { return }
            consecutiveReportFailures = 0
            guard report.isReady else { confirmedSession = nil; phase = .verifying; return }
            guard expectedIdentity == nil || report.identity == expectedIdentity else {
                let mismatchIdentity = expectedIdentity
                let mismatchAttempt = pendingAttemptID
                recordStage(.sessionConfirm, start: confirmStart, succeeded: false, detailCode: "providerMismatch")
                let mismatchDetail = TunnelFailureDetail(
                    kind: TunnelControlError.providerMismatch.code,
                    stage: .sessionConfirm,
                    detailCode: "providerMismatch",
                    recoveryAction: .retryConnect,
                    userMessage: "运行中的配置与本次请求不一致，请断开后重试。"
                )
                if attemptFirstFailure == nil {
                    attemptFirstFailure = mismatchDetail
                }
                startDeadline = nil
                failure = .providerMismatch
                failureDetail = attemptFirstFailure
                phase = .failed
                activeIdentity = nil
                confirmedSession = nil
                if let mismatchAttempt, !attemptFinalized {
                    finalizeAttempt(attemptID: mismatchAttempt, identity: mismatchIdentity, sessionID: report.sessionID,
                                    succeeded: false, cleanupResult: "identity_mismatch")
                }
                await onAttemptFinished?(mismatchIdentity, false)
                return
            }
            startDeadline = nil
            confirmedSession = report
            activeIdentity = report.identity
            failure = nil
            failureDetail = nil
            phase = .connected
            if let confirmedIdentity = report.identity {
                confirmedGoodIdentity = confirmedIdentity
                if let attemptID = pendingAttemptID, !attemptFinalized {
                    recordStage(.sessionConfirm, start: confirmStart, succeeded: true)
                    attemptLastConfirmed = .sessionConfirm
                    finalizeAttempt(attemptID: attemptID, identity: confirmedIdentity, sessionID: report.sessionID,
                                    succeeded: true, cleanupResult: "connected")
                    await onSessionConfirmed?(confirmedIdentity, attemptID)
                    await onAttemptFinished?(confirmedIdentity, true)
                }
            }
        } catch is CancellationError {
            return
        } catch {
            guard sequence == refreshSequence else { return }
            let errorKind = (error as? TunnelControlError) ?? .providerUnreachable
            // 已连接会话从后台唤醒时可能遭遇单次瞬时 IPC 超时，容忍一次抖动避免误报断连。
            if phase == .connected && systemStatus == .connected && errorKind == .providerUnreachable && startDeadline == nil {
                consecutiveReportFailures += 1
                if consecutiveReportFailures < 2 {
                    return
                }
            } else {
                consecutiveReportFailures = 0
            }
            if attemptFirstFailure == nil {
                attemptFirstFailure = captureFailureDetail(fallbackKind: errorKind, stage: .sessionConfirm)
            }
            confirmedSession = nil
            failure = errorKind
            failureDetail = attemptFirstFailure
            phase = failure == .unsupportedEnvironment ? .unavailable : .failed
            if let failedAttempt = pendingAttemptID, !attemptFinalized, startDeadline == nil {
                let failedIdentity = expectedIdentity
                finalizeAttempt(attemptID: failedAttempt, identity: failedIdentity, sessionID: nil,
                                succeeded: false, cleanupResult: "report_failed")
                await onAttemptFinished?(failedIdentity, false)
            }
        }
    }

    private func requireCurrent(_ token: UUID) throws {
        try Task.checkCancellation()
        guard desiredRequest == token else { throw CancellationError() }
    }

    private func apply(_ status: SystemTunnelStatus) {
        switch status {
        case .invalid: phase = .unconfigured; activeIdentity = nil; confirmedSession = nil
        case .disconnected: phase = .disconnected; activeIdentity = nil; confirmedSession = nil
        case .connecting: phase = .connecting; confirmedSession = nil
        case .connected: if phase != .connected { phase = .verifying }
        case .reasserting: phase = .reasserting; confirmedSession = nil
        case .disconnecting: phase = .disconnecting; confirmedSession = nil
        }
    }

    private func monotonicMs() -> Int64 {
        Int64(now() * 1000)
    }

    private func recordStage(
        _ stage: AttemptStage,
        start: Int64,
        succeeded: Bool,
        errorDomain: String? = nil,
        errorCode: Int? = nil,
        detailCode: String? = nil
    ) {
        attemptStages.append(StageTiming(
            stage: stage,
            startedAtMonotonicMs: start,
            endedAtMonotonicMs: monotonicMs(),
            succeeded: succeeded,
            errorDomain: errorDomain,
            errorCode: errorCode,
            detailCode: detailCode
        ))
    }

    private func captureFailureDetail(fallbackKind: TunnelControlError, stage: AttemptStage, underlyingError: (any Error)? = nil) -> TunnelFailureDetail {
        if let driverDetail = driver.lastFailureDetail {
            return driverDetail
        }
        let nsError = underlyingError.map { $0 as NSError }
        let errorDomain = nsError?.domain
        let errorCode = nsError?.code
        let recovery: FailureRecoveryAction
        let message: String
        switch fallbackKind {
        case .busy:
            recovery = .none
            message = "连接操作仍在进行，请稍候。"
        case .unsupportedEnvironment:
            recovery = .none
            message = "模拟器可验证配置管理，系统隧道需要在真实设备上验证。"
        case .extensionApprovalRequired:
            recovery = .openLoginItemsSettings
            message = "请在系统设置中允许 Velune 网络扩展或后台项目后重试。"
        case .preferencesUnavailable:
            recovery = .openVPNSettings
            message = "无法保存或读取 VPN 配置，请在系统设置中检查 Velune 的 VPN 授权。"
        case .providerMismatch:
            recovery = .retryConnect
            message = "运行中的配置与本次请求不一致，请断开后重试。"
        case .providerUnreachable:
            recovery = .retryConnect
            message = "无法联系隧道扩展或本地代理，请断开后重试。"
        case .preparationFailed:
            recovery = .retryResources
            if let nsError, nsError.domain == NSCocoaErrorDomain || nsError.domain == NSPOSIXErrorDomain {
                message = "准备运行配置失败（\(nsError.domain) \(nsError.code)），请重试或重新准备资源。"
            } else {
                message = "当前配置尚未准备好，请先完成配置准备后重试。"
            }
        case .startFailed:
            recovery = .retryConnect
            message = "连接未能启动，请检查系统授权与网络后重试。"
        }
        return TunnelFailureDetail(
            kind: fallbackKind.code,
            stage: stage,
            errorDomain: errorDomain,
            errorCode: errorCode,
            recoveryAction: recovery,
            userMessage: message
        )
    }

    private func finalizeAttempt(
        attemptID: UUID,
        identity: TunnelIdentity?,
        sessionID: UUID?,
        succeeded: Bool,
        cleanupResult: String
    ) {
        guard !attemptFinalized else { return }
        attemptFinalized = true
        pendingAttemptID = nil
        let driverTimings = driver.attemptStageTimings(for: attemptID)
        let mergedStages = attemptStages + driverTimings
        lastAttempt = ConnectionAttemptRecord(
            attemptID: attemptID,
            sessionID: sessionID,
            runtimeVersionID: identity?.revisionID ?? attemptContext.runtimeVersionID,
            buildVersion: attemptContext.buildVersion,
            target: driver.targetKind,
            cacheHitReason: attemptContext.cacheHitReason,
            authorizationRequired: attemptAuthorizationRequired,
            resourceCount: attemptContext.resourceCount,
            resourceBytes: attemptContext.resourceBytes,
            stages: mergedStages,
            lastConfirmedStage: succeeded ? .sessionConfirm : attemptLastConfirmed,
            firstFailure: succeeded ? nil : attemptFirstFailure,
            cleanupResult: cleanupResult,
            startedAtMilliseconds: attemptStartedWallMs,
            finishedAtMilliseconds: Int64(Date().timeIntervalSince1970 * 1000)
        )
    }
}
