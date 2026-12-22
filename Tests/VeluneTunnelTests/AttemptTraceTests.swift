import Foundation
import Testing
@testable import VeluneTunnel

@MainActor private final class AttemptTestDriver: TunnelDriving {
    var targetKind: ConnectionTarget = .macSystemProxy
    var status: SystemTunnelStatus = .disconnected
    var lastFailureDetail: TunnelFailureDetail?
    var issuedAttemptIDs: [UUID] = []
    var timingsByAttempt: [UUID: [StageTiming]] = [:]
    var reportedStage: AttemptStage?
    var currentReport = ProviderReport(phase: .stopped)
    var failStartWith: TunnelControlError?

    func currentStatus() async throws -> SystemTunnelStatus { status }
    func configure() async throws {}
    func start(_ identity: TunnelIdentity) async throws {
        status = .connecting
        if let failStartWith { throw failStartWith }
    }
    func start(_ identity: TunnelIdentity, attemptID: UUID) async throws {
        issuedAttemptIDs.append(attemptID)
        try await start(identity)
    }
    func stop() async { status = .disconnected }
    func report() async throws -> ProviderReport { currentReport }
    func attemptStageTimings(for attemptID: UUID) -> [StageTiming] { timingsByAttempt[attemptID] ?? [] }
    func lastReportedStage(for identity: TunnelIdentity, attemptID: UUID?) -> AttemptStage? { reportedStage }
}

@MainActor private final class AttemptClock { var now: TimeInterval = 100 }

@Suite(.timeLimit(.minutes(1)))
@MainActor struct AttemptTraceTests {
    @Test func attemptIDCorrelatesAcrossDriverAndConfirmedCallback() async throws {
        let driver = AttemptTestDriver()
        let clock = AttemptClock()
        let controller = TunnelController(driver: driver, startTimeout: 5, now: { clock.now })
        let id = TunnelIdentity(profileID: UUID(), revisionID: UUID())
        var confirmedArgs: (TunnelIdentity, UUID)?
        var finishedArgs: (TunnelIdentity?, Bool)?
        controller.onSessionConfirmed = { identity, attempt in confirmedArgs = (identity, attempt) }
        controller.onAttemptFinished = { identity, ok in finishedArgs = (identity, ok) }

        let context = ConnectionAttemptContext(cacheHitReason: .staleAllowed, authorizationRequired: false,
                                               resourceCount: 2, resourceBytes: 2048, buildVersion: "1")
        try await controller.connect(context: context) { id }
        let attemptID = try #require(controller.currentAttemptID)
        #expect(driver.issuedAttemptIDs == [attemptID])
        driver.timingsByAttempt[attemptID] = [
            StageTiming(stage: .localProxyProbe, startedAtMonotonicMs: 100_010, endedAtMonotonicMs: 100_025, succeeded: true)
        ]

        driver.status = .connected
        driver.currentReport = ProviderReport(phase: .running, sessionID: UUID(), identity: id)
        await controller.refresh()

        #expect(confirmedArgs?.0 == id)
        #expect(confirmedArgs?.1 == attemptID)
        #expect(finishedArgs?.0 == id)
        #expect(finishedArgs?.1 == true)
        #expect(controller.confirmedGoodIdentity == id)

        let record = try #require(controller.lastAttempt)
        #expect(record.attemptID == attemptID)
        #expect(record.target == .macSystemProxy)
        #expect(record.cacheHitReason == .staleAllowed)
        #expect(record.resourceCount == 2)
        #expect(record.resourceBytes == 2048)
        #expect(record.firstFailure == nil)
        #expect(record.lastConfirmedStage == .sessionConfirm)
        #expect(record.stages.contains { $0.stage == .localProxyProbe && $0.durationMs == 15 })
    }

    @Test func delayedTimeoutTriggersFinishedCallbackAndPreservesFirstFailure() async throws {
        let driver = AttemptTestDriver()
        let clock = AttemptClock()
        let controller = TunnelController(driver: driver, startTimeout: 5, now: { clock.now })
        let id = TunnelIdentity(profileID: UUID(), revisionID: UUID())
        var finished: (TunnelIdentity?, Bool)?
        controller.onAttemptFinished = { identity, ok in finished = (identity, ok) }

        try await controller.connect { id }
        driver.reportedStage = .kernelParse
        driver.lastFailureDetail = TunnelFailureDetail(
            kind: TunnelControlError.startFailed.code,
            stage: .kernelParse,
            errorDomain: "VeluneCore",
            errorCode: 1,
            detailCode: "parseFailed",
            recoveryAction: .retryResources,
            userMessage: "内核拒绝运行配置，请检查节点、规则与数据库。"
        )
        clock.now += 6
        await controller.refresh()

        #expect(controller.phase == .failed)
        #expect(finished?.0 == id)
        #expect(finished?.1 == false)
        #expect(controller.failureDetail?.stage == .kernelParse)
        #expect(controller.lastAttempt?.firstFailure?.detailCode == "parseFailed")
        #expect(controller.lastAttempt?.cleanupResult == "confirm_timeout")
    }

    @Test func startupTraceSupportsLegacyAndExtendedFormats() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }

        let revision = UUID()
        let legacy = #"{"revision":"\#(revision.uuidString)","stage":"parsing"}"#
        try Data(legacy.utf8).write(to: root.appendingPathComponent("tunnel-start.json"))
        #expect(TunnelStartupTrace.lastStage(in: root, revision: revision) == .parsing)
        #expect(TunnelStartupTrace.read(in: root, revision: revision)?.attemptID == nil)

        let attempt = UUID()
        let extended = TunnelStartupTrace(
            revision: revision,
            stage: .settingsFailed,
            attemptID: attempt,
            interfaceType: "wifi",
            resourceCount: 1,
            resourceBytes: 4096,
            errorDomain: "NEVPNErrorDomain",
            errorCode: 2,
            stages: [StageTiming(stage: .interfaceWait, startedAtMonotonicMs: 10, endedAtMonotonicMs: 40, succeeded: true)]
        )
        extended.write(in: root)
        let read = try #require(TunnelStartupTrace.read(in: root, revision: revision, attemptID: attempt))
        #expect(read.stage == .settingsFailed)
        #expect(read.interfaceType == "wifi")
        #expect(read.errorCode == 2)
        #expect(TunnelStartupTrace.read(in: root, revision: revision, attemptID: UUID()) == nil)
    }

    @Test func sanitizedSummaryStripsUnsafeCharactersAndOmitsSecrets() {
        let record = ConnectionAttemptRecord(
            attemptID: UUID(),
            target: .iosTunnel,
            cacheHitReason: .exactMatch,
            authorizationRequired: false,
            resourceCount: 0,
            resourceBytes: 0,
            stages: [
                StageTiming(stage: .resolveVersion, startedAtMonotonicMs: 1, endedAtMonotonicMs: 5, succeeded: true,
                            errorDomain: "https://secret.example/sub?token=abc", errorCode: 7, detailCode: "ok")
            ],
            lastConfirmedStage: .resolveVersion,
            firstFailure: nil,
            startedAtMilliseconds: 1000,
            finishedAtMilliseconds: 1010
        )
        let text = record.sanitizedSummaryText()
        #expect(!text.contains("://"))
        #expect(!text.contains("?"))
        #expect(!text.contains("=" + "abc"))
        #expect(text.contains("resolveVersion"))
    }
}
