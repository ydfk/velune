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
}

@MainActor public protocol TunnelDriving: AnyObject {
    func currentStatus() async throws -> SystemTunnelStatus
    func configure() async throws
    func start(_ identity: TunnelIdentity) async throws
    func stop() async
    func report() async throws -> ProviderReport
}

// 系统状态是连接事实；扩展还需回报本次会话，按钮动作不会直接生成“已连接”。
@MainActor @Observable public final class TunnelController {
    public private(set) var phase: ConnectionPhase = .unconfigured
    public private(set) var systemStatus: SystemTunnelStatus = .invalid
    public private(set) var activeIdentity: TunnelIdentity?
    public private(set) var confirmedSession: ProviderReport?
    public private(set) var failure: TunnelControlError?

    @ObservationIgnored private let driver: any TunnelDriving
    @ObservationIgnored private var pending: UUID?
    @ObservationIgnored private var desiredRequest: UUID?
    @ObservationIgnored private var expectedIdentity: TunnelIdentity?
    @ObservationIgnored private let now: @MainActor () -> TimeInterval
    @ObservationIgnored private let startTimeout: TimeInterval
    @ObservationIgnored private var startDeadline: TimeInterval?
    @ObservationIgnored private var refreshSequence: UInt64 = 0

    public init(driver: any TunnelDriving, startTimeout: TimeInterval = 30,
                now: @escaping @MainActor () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.driver = driver
        self.startTimeout = min(max(startTimeout, 1), 120)
        self.now = now
    }

    public var canConnect: Bool { pending == nil && startDeadline == nil && !systemStatus.isActive && [.unconfigured, .disconnected, .failed].contains(phase) }
    public var canDisconnect: Bool { pending != nil || startDeadline != nil || systemStatus.isActive }

    public func connect(prepare: @MainActor () async throws -> TunnelIdentity) async throws {
        guard canConnect else { throw TunnelControlError.busy }
        let token = UUID()
        pending = token
        refreshSequence &+= 1
        desiredRequest = token
        confirmedSession = nil
        failure = nil
        var startIssued = false
        defer {
            pending = nil
            if desiredRequest == nil && !systemStatus.isActive { phase = .disconnected }
        }
        do {
            let observed = try await driver.currentStatus()
            try requireCurrent(token)
            systemStatus = observed
            guard !observed.isActive else {
                apply(observed)
                throw TunnelControlError.busy
            }
            phase = .preparing
            let identity = try await prepare()
            try requireCurrent(token)
            phase = .starting
            try await driver.configure()
            try requireCurrent(token)
            expectedIdentity = identity
            startIssued = true
            startDeadline = now() + startTimeout
            try await driver.start(identity)
            try requireCurrent(token)
            phase = .connecting
            await refresh()
        } catch {
            if error is CancellationError || desiredRequest != token {
                if startIssued { await driver.stop() }
                desiredRequest = nil
                startDeadline = nil
                expectedIdentity = nil
                systemStatus = (try? await driver.currentStatus()) ?? systemStatus
                phase = systemStatus.isActive ? .disconnecting : .disconnected
                throw CancellationError()
            }
            if startIssued {
                await driver.stop()
                startDeadline = nil
                systemStatus = (try? await driver.currentStatus()) ?? systemStatus
            }
            failure = (error as? TunnelControlError) ?? (startIssued ? .startFailed : .preparationFailed)
            if failure != .busy { phase = failure == .unsupportedEnvironment ? .unavailable : .failed }
            throw error
        }
    }

    public func disconnect() async {
        desiredRequest = nil
        confirmedSession = nil
        startDeadline = nil
        expectedIdentity = nil
        refreshSequence &+= 1
        failure = nil
        phase = .disconnecting
        await driver.stop()
        let status = (try? await driver.currentStatus()) ?? systemStatus
        systemStatus = status
        if pending == nil { apply(status) }
        activeIdentity = nil
    }

    public func refresh() async {
        refreshSequence &+= 1
        let sequence = refreshSequence
        do {
            let status = try await driver.currentStatus()
            guard sequence == refreshSequence else { return }
            systemStatus = status
            if pending != nil && [.preparing, .starting, .disconnecting].contains(phase) { return }
            if status.isActive {
                startDeadline = nil
            } else if let deadline = startDeadline {
                if now() < deadline { phase = .connecting; return }
                await driver.stop()
                guard sequence == refreshSequence else { return }
                startDeadline = nil
                failure = .startFailed
                phase = .failed
                return
            }
            apply(status)
            guard status == .connected else { return }
            let report = try await driver.report()
            guard sequence == refreshSequence, systemStatus == .connected else { return }
            guard report.isReady else { confirmedSession = nil; phase = .verifying; return }
            guard expectedIdentity == nil || report.identity == expectedIdentity else {
                failure = .providerMismatch
                phase = .failed
                activeIdentity = nil
                confirmedSession = nil
                return
            }
            confirmedSession = report
            activeIdentity = report.identity
            failure = nil
            phase = .connected
        } catch is CancellationError {
            return
        } catch {
            guard sequence == refreshSequence else { return }
            confirmedSession = nil
            failure = (error as? TunnelControlError) ?? .providerUnreachable
            phase = failure == .unsupportedEnvironment ? .unavailable : .failed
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
}
