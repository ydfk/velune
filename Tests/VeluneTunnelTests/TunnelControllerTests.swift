import Foundation
import Testing
@testable import VeluneTunnel

@MainActor private final class Suspension {
    private var entered = false
    private var enteredWaiter: CheckedContinuation<Void, Never>?
    private var blocked: CheckedContinuation<Void, Never>?

    func run() async {
        await withCheckedContinuation { continuation in
            blocked = continuation
            entered = true
            enteredWaiter?.resume()
            enteredWaiter = nil
        }
    }

    func waitForEntry() async {
        if entered { return }
        await withCheckedContinuation { enteredWaiter = $0 }
    }

    func release() { blocked?.resume(); blocked = nil }
}

@MainActor private final class Driver: TunnelDriving {
    var status: SystemTunnelStatus = .disconnected
    var calls: [String] = []
    var configureGate: Suspension?
    var startGate: Suspension?
    var reportGate: Suspension?
    var failure: TunnelControlError?
    var startFailure: TunnelControlError?
    var statusAfterStart: SystemTunnelStatus = .connecting
    var currentReport = ProviderReport(phase: .stopped)
    var reportError: TunnelControlError?

    func currentStatus() async throws -> SystemTunnelStatus { status }
    func configure() async throws {
        calls.append("configure")
        await configureGate?.run()
        if let failure { throw failure }
    }
    func start(_ identity: TunnelIdentity) async throws {
        calls.append("start")
        await startGate?.run()
        status = statusAfterStart
        if let startFailure { throw startFailure }
    }
    func stop() async { calls.append("stop"); status = .disconnected }
    func report() async throws -> ProviderReport {
        if let reportError { throw reportError }
        let report = currentReport
        await reportGate?.run()
        return report
    }
}

@MainActor private final class TestClock { var instant: TimeInterval = 10 }

@Suite(.timeLimit(.minutes(1)))
@MainActor struct TunnelControllerTests {
    private func identity() -> TunnelIdentity { TunnelIdentity(profileID: UUID(), revisionID: UUID()) }

    @Test func authorizationDelayDoesNotConsumeConfirmationTimeout() async throws {
        let driver = Driver(), clock = TestClock(), gate = Suspension()
        driver.startGate = gate
        let controller = TunnelController(driver: driver, startTimeout: 5, now: { clock.instant })
        let id = identity()
        let connecting = Task { try await controller.connect { id } }
        await gate.waitForEntry()
        clock.instant += 45
        gate.release()
        try await connecting.value
        #expect(controller.phase == .connecting)
        #expect(controller.failure == nil)
        clock.instant += 6
        await controller.refresh()
        #expect(controller.failure == .startFailed)
    }

    @Test func startDoesNotClaimConnectedUntilSystemAndProviderAgree() async throws {
        let driver = Driver(), id = identity()
        let controller = TunnelController(driver: driver)
        try await controller.connect { id }
        #expect(controller.phase == .connecting)
        #expect(!controller.canConnect)
        driver.status = .connected
        driver.currentReport = ProviderReport(phase: .starting)
        await controller.refresh()
        #expect(controller.phase == .verifying)
        driver.currentReport = ProviderReport(phase: .running, sessionID: UUID(), identity: id)
        await controller.refresh()
        #expect(controller.phase == .connected)
        #expect(controller.activeIdentity == id)
    }

    @Test func cancellationDuringPreparationNeverConfiguresOrStarts() async throws {
        let driver = Driver(), gate = Suspension(), id = identity()
        let controller = TunnelController(driver: driver)
        let work = Task { try await controller.connect { await gate.run(); return id } }
        await gate.waitForEntry()
        await controller.disconnect()
        #expect(!controller.canConnect)
        gate.release()
        await #expect(throws: CancellationError.self) { try await work.value }
        #expect(driver.calls == ["stop"])
        #expect(controller.phase == .disconnected)
        #expect(controller.canConnect)
    }

    @Test func cancellationDuringPreferenceSaveNeverStarts() async throws {
        let driver = Driver(), gate = Suspension(), id = identity()
        driver.configureGate = gate
        let controller = TunnelController(driver: driver)
        let work = Task { try await controller.connect { id } }
        await gate.waitForEntry()
        await controller.disconnect()
        gate.release()
        await #expect(throws: CancellationError.self) { try await work.value }
        #expect(driver.calls == ["configure", "stop"])
    }

    @Test func lateStartIsStoppedBeforeAnotherStartCanBegin() async throws {
        let driver = Driver(), gate = Suspension(), id = identity()
        driver.startGate = gate
        let controller = TunnelController(driver: driver)
        let work = Task { try await controller.connect { id } }
        await gate.waitForEntry()
        await controller.disconnect()
        await #expect(throws: TunnelControlError.busy) { try await controller.connect { id } }
        gate.release()
        await #expect(throws: CancellationError.self) { try await work.value }
        #expect(driver.calls == ["configure", "start", "stop", "stop"])
        #expect(driver.status == .disconnected)
        #expect(controller.canConnect)
    }

    @Test func mismatchedProviderCannotBePresentedAsRequestedConnection() async throws {
        let driver = Driver(), id = identity()
        let controller = TunnelController(driver: driver)
        try await controller.connect { id }
        driver.status = .connected
        driver.currentReport = ProviderReport(phase: .running, sessionID: UUID(), identity: identity())
        await controller.refresh()
        #expect(controller.phase == .failed)
        #expect(controller.failure == .providerMismatch)
        #expect(controller.activeIdentity == nil)
        #expect(controller.canDisconnect)
        #expect(!controller.canConnect)
    }

    @Test func restoreAdoptsActualRunningIdentityWithoutStartingAnything() async throws {
        let driver = Driver(), id = identity()
        driver.status = .connected
        driver.currentReport = ProviderReport(phase: .running, sessionID: UUID(), identity: id)
        let controller = TunnelController(driver: driver)
        await controller.refresh()
        #expect(controller.activeIdentity == id)
        #expect(driver.calls.isEmpty)
    }

    @Test func staleProviderReplyAfterDisconnectIsIgnored() async throws {
        let driver = Driver(), gate = Suspension(), id = identity()
        driver.status = .connected
        driver.currentReport = ProviderReport(phase: .running, sessionID: UUID(), identity: id)
        driver.reportGate = gate
        let controller = TunnelController(driver: driver)
        let refresh = Task { await controller.refresh() }
        await gate.waitForEntry()
        await controller.disconnect()
        gate.release()
        await refresh.value
        #expect(controller.phase == .disconnected)
        #expect(controller.activeIdentity == nil)
    }

    @Test func staleProviderReplyCannotInterruptNewPreparation() async throws {
        let driver = Driver(), reportGate = Suspension(), prepareGate = Suspension(), id = identity()
        driver.status = .connected
        driver.currentReport = ProviderReport(phase: .running, sessionID: UUID(), identity: id)
        driver.reportGate = reportGate
        let controller = TunnelController(driver: driver)
        let refresh = Task { await controller.refresh() }
        await reportGate.waitForEntry()
        driver.status = .disconnected
        await controller.refresh()
        let connecting = Task { try await controller.connect { await prepareGate.run(); return id } }
        await prepareGate.waitForEntry()
        reportGate.release()
        await refresh.value
        #expect(controller.phase == .preparing)
        #expect(controller.activeIdentity == nil)
        prepareGate.release()
        try await connecting.value
    }

    @Test func providerExitBeforeHandshakeIsVisibleUntilRetry() async throws {
        let driver = Driver(), id = identity()
        let controller = TunnelController(driver: driver)
        try await controller.connect { id }
        driver.status = .disconnecting
        await controller.refresh()
        driver.status = .disconnected
        await controller.refresh()
        await controller.refresh()
        #expect(controller.phase == .failed)
        #expect(controller.failure == .startFailed)
        #expect(controller.canConnect)
        try await controller.connect { id }
        #expect(controller.failure == nil)
        await controller.disconnect()
        await controller.refresh()
        #expect(controller.phase == .disconnected)
        #expect(controller.failure == nil)
    }

    @Test func startupStageOnlyMatchesCurrentSnapshot() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let revision = UUID()
        TunnelStartupTrace(revision: revision, stage: .runtime).write(in: root)
        #expect(TunnelStartupTrace.lastStage(in: root, revision: revision) == .runtime)
        #expect(TunnelStartupTrace.lastStage(in: root, revision: UUID()) == nil)
        TunnelStartupTrace(revision: revision, stage: .ready).write(in: root)
        #expect(TunnelStartupTrace.lastStage(in: root, revision: revision) == .ready)
    }

    @Test func connectingWithoutProviderHandshakeHasDeadline() async throws {
        let driver = Driver(), clock = TestClock()
        let controller = TunnelController(driver: driver, startTimeout: 5, now: { clock.instant })
        try await controller.connect { identity() }
        clock.instant += 6
        await controller.refresh()
        #expect(controller.failure == .startFailed)
        #expect(driver.calls.last == "stop")
        await controller.refresh()
        #expect(controller.canConnect)
    }

    @Test func delayedSystemStartIsBoundedAndPreventsDuplicateStart() async throws {
        let driver = Driver(), id = identity()
        driver.statusAfterStart = .disconnected
        let clock = TestClock()
        let controller = TunnelController(driver: driver, startTimeout: 5, now: { clock.instant })
        try await controller.connect { id }
        #expect(controller.phase == .connecting)
        #expect(controller.canDisconnect)
        await #expect(throws: TunnelControlError.busy) { try await controller.connect { id } }
        clock.instant = 16
        await controller.refresh()
        #expect(controller.phase == .failed)
        #expect(controller.failure == .startFailed)
        #expect(controller.canConnect)
        #expect(driver.calls == ["configure", "start", "stop"])
    }

    @Test func preparationFailureLeavesSystemConfigurationUntouched() async throws {
        let driver = Driver()
        let controller = TunnelController(driver: driver)
        await #expect(throws: TunnelControlError.preparationFailed) {
            try await controller.connect { throw TunnelControlError.preparationFailed }
        }
        #expect(driver.calls.isEmpty)
        #expect(controller.phase == .failed)
        #expect(controller.canConnect)
    }
}

extension TunnelControllerTests {
    @Test func failedStartIsStoppedAndDoesNotRemainBusy() async throws {
        let driver = Driver(), id = identity()
        driver.startFailure = .startFailed
        let controller = TunnelController(driver: driver)
        await #expect(throws: TunnelControlError.startFailed) { try await controller.connect { id } }
        #expect(driver.calls == ["configure", "start", "stop"])
        #expect(controller.phase == .failed)
        #expect(controller.canConnect)
        #expect(driver.status == .disconnected)
    }

    @Test func singleTransientReportTimeoutWhileConnectedDoesNotFlipToFailed() async throws {
        let driver = Driver(), id = identity()
        let controller = TunnelController(driver: driver)
        driver.status = .connected
        driver.currentReport = ProviderReport(phase: .running, sessionID: UUID(), identity: id, memoryFootprintBytes: 22 * 1_048_576)
        await controller.refresh()
        #expect(controller.phase == .connected)

        // 单次唤醒 IPC 超时容忍，保持已连接态。
        driver.reportError = .providerUnreachable
        await controller.refresh()
        #expect(controller.phase == .connected)
        #expect(controller.failure == nil)

        // 连续两次超时才判定为失败。
        await controller.refresh()
        #expect(controller.phase == .failed)
        #expect(controller.failure == .providerUnreachable)

        // 恢复通讯后自动回到已连接态。
        driver.reportError = nil
        await controller.refresh()
        #expect(controller.phase == .connected)
        #expect(controller.failure == nil)
    }
}
