import Foundation
import Testing
@testable import VeluneTunnel

private let stream = "00000001-0000-4000-8000-000000000001"
private func event(_ sequence: Int64, level: CoreLogLevel = .info) -> CoreLogEntry {
    CoreLogEntry(sequence: sequence, recordedAtMilliseconds: 1_000, level: level, kind: .tcp, reason: .none)
}
private func logPage(_ entries: [CoreLogEntry], latest: Int64 = 2, next: Int64? = nil, cleared: Int64 = 0) -> CoreControlReply {
    CoreControlReply(logs: CoreLogPage(streamID: stream, items: entries, retained: Int(latest - cleared), total: Int(latest - cleared), latestSequence: latest,
        nextBefore: next, evicted: 0, clearedThrough: cleared, captureLevel: .info))
}
struct LogCodecTests {
    @Test func logsRequireDescendingUniqueCursorsAndCompleteFirstPage() throws {
        let request = CoreControlRequest(.logs, limit: 1)
        try logPage([event(2)], next: 2).validate(for: request)
        for reply in [logPage([event(1), event(2)]), logPage([event(2), event(2)]), logPage([], latest: 2), logPage([event(2)], next: 1)] {
            #expect(throws: TunnelMessageError.invalidMessage) { try reply.validate(for: request) }
        }
        #expect(throws: CoreControlFailure.invalidRequest) { try CoreControlCodec.encode(CoreControlRequest(.logs, logBefore: -1)) }
        #expect(throws: TunnelMessageError.invalidMessage) { try logPage([event(2)]).validate(for: CoreControlRequest(.logs, logBefore: 2)) }
    }
    @Test func settingAckAndMetadataAreValidatedWithoutIntegerOverflow() {
        #expect(throws: TunnelMessageError.invalidMessage) { try CoreControlReply(logSettings: CoreLogSettings(level: .error)).validate(for: CoreControlRequest(.setLogLevel, logLevel: .info)) }
        let corrupt = CoreLogPage(streamID: stream, items: [], retained: 256, total: 0, latestSequence: .max, evicted: .max, clearedThrough: 0, captureLevel: .info)
        #expect(throws: TunnelMessageError.invalidMessage) { try CoreControlReply(logs: corrupt).validate(for: CoreControlRequest(.logs)) }
        #expect(throws: CoreControlFailure.invalidRequest) { try CoreControlCodec.encode(CoreControlRequest(.setLogLevel)) }
    }
    @Test func unknownFreeTextCodesCannotDecodeIntoDiagnosticEntries() throws {
        var object = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(event(1))) as? [String: Any])
        object["kind"] = "credential-secret"
        #expect(throws: (any Error).self) { try JSONDecoder().decode(CoreLogEntry.self, from: JSONSerialization.data(withJSONObject: object)) }
    }
}
@MainActor private final class LogDriver: CoreControlling {
    var reply = logPage([event(2)], next: 2)
    var blocked = false
    private var pending: CheckedContinuation<CoreControlReply, any Error>?
    private var waiter: CheckedContinuation<Void, Never>?
    var requests: [CoreControlRequest] = []
    func control(_ request: CoreControlRequest, session: ProviderReport) async throws -> CoreControlReply {
        requests.append(request)
        if blocked { blocked = false; return try await withCheckedThrowingContinuation { pending = $0; waiter?.resume(); waiter = nil } }
        if request.command == .setLogLevel { return CoreControlReply(logSettings: CoreLogSettings(level: request.logLevel!)) }
        return reply
    }
    func wait() async { if pending != nil { return }; await withCheckedContinuation { waiter = $0 } }
    func answer(_ reply: CoreControlReply) { pending?.resume(returning: reply); pending = nil }
}
@Suite(.timeLimit(.minutes(1))) @MainActor struct LogControllerTests {
    private func source() -> ProviderReport { ProviderReport(phase: .running, sessionID: UUID(), identity: TunnelIdentity(profileID: UUID(), revisionID: UUID())) }
    @Test func olderPagesCacheAndFailurePreserveLoadedScope() async {
        let driver = LogDriver(), cache = LogHistoryCache(), session = source()
        cache.bind(session); let model = LogController(driver: driver, cache: cache); model.bind(session)
        await model.reload(); driver.reply = logPage([event(1)])
        await model.older(); #expect(model.snapshot?.entries.map(\.sequence) == [2, 1] && driver.requests.last?.logBefore == 2)
        driver.reply = CoreControlReply(error: .operationFailed); await model.reload()
        #expect(model.snapshot?.entries.count == 2 && model.failure != nil && model.lastReadFailed)
        cache.bind(nil); model.bind(nil)
        let reopened = LogController(driver: driver, cache: cache)
        #expect(reopened.snapshot?.entries.count == 2 && reopened.session == nil)
    }
    @Test func oldReadCannotOverwriteNewGlobalHistoryOrClosedView() async {
        let driver = LogDriver(), cache = LogHistoryCache(), session = source()
        cache.bind(session); let model = LogController(driver: driver, cache: cache); model.bind(session); driver.blocked = true
        let task = Task { await model.reload() }; await driver.wait()
        cache.bind(source()); driver.answer(logPage([event(2)], next: 2)); await task.value
        #expect(model.snapshot == nil && cache.snapshot == nil)
        cache.bind(session); driver.blocked = true
        let next = Task { await model.reload() }; await driver.wait(); model.suspend()
        driver.answer(logPage([event(2)], next: 2)); await next.value
        #expect(model.snapshot == nil && !model.loading)
    }
    @Test func lateClearCannotEraseANewerViewsCachedSnapshot() async {
        let oldDriver = LogDriver(), newDriver = LogDriver(), cache = LogHistoryCache(), oldSource = source(), newSource = source()
        cache.bind(oldSource)
        let oldModel = LogController(driver: oldDriver, cache: cache); oldModel.bind(oldSource)
        oldDriver.blocked = true
        let clear = Task { await oldModel.clear() }; await oldDriver.wait()
        cache.bind(newSource)
        let newModel = LogController(driver: newDriver, cache: cache); newModel.bind(newSource); await newModel.reload()
        oldDriver.answer(logPage([], latest: 2, cleared: 2)); await clear.value
        #expect(cache.snapshot?.source == newSource && cache.snapshot?.entries.map(\.sequence) == [2])
        #expect(oldDriver.requests.count == 1)
    }
    @Test func clearingAndSourceChangesCannotResurrectOldRows() async {
        let driver = LogDriver(), cache = LogHistoryCache(), session = source()
        cache.bind(session); let model = LogController(driver: driver, cache: cache); model.bind(session); await model.reload()
        driver.reply = CoreControlReply(error: .operationFailed); await model.clear()
        #expect(model.failure != nil && !model.lastReadFailed && model.snapshot?.entries.count == 1)
        driver.reply = logPage([], latest: 2, cleared: 2)
        await model.clear(); #expect(model.snapshot?.entries.isEmpty == true && model.snapshot?.page.clearedThrough == 2)
        let new = source(); cache.bind(new); model.bind(new)
        #expect(model.snapshot == nil && cache.snapshot == nil)
    }
}
@MainActor struct DiagnosticReportTests {
    private func source() -> ProviderReport { ProviderReport(phase: .running, sessionID: UUID(), identity: TunnelIdentity(profileID: UUID(), revisionID: UUID())) }
    @Test func exportAllowlistExcludesIdentitiesAndInvalidVersionText() throws {
        let source = source(), page = try #require(logPage([event(2), event(1)]).logs)
        let snapshot = LogReadSnapshot(source: source, entries: page.items, page: page, readAt: Date(), minimumLevel: .info)
        let env = DiagnosticEnvironment(platform: .iOS, os: OperatingSystemVersion(majorVersion: 26, minorVersion: 5, patchVersion: 0), appVersion: "https://credential-secret", buildVersion: "1")
        let host = DiagnosticHostState(phase: .unavailable, systemStatus: .invalid, failure: .unsupportedEnvironment, mode: .localCore)
        let report = DiagnosticReport(environment: env, host: host, snapshot: snapshot, current: nil)
        let failed = DiagnosticReport(environment: env, host: host, snapshot: snapshot, current: source, logReadFailed: true)
        #expect(try DiagnosticReport.decode(failed.encoded()).logAccess == .failed)
        #expect(failed.coverage?.currentSource == true && failed.entries.count == 2)
        let emptyFailure = DiagnosticReport(environment: env, host: host, snapshot: nil, current: source, logReadFailed: true)
        #expect(try DiagnosticReport.decode(emptyFailure.encoded()).logAccess == .failed && emptyFailure.entries.isEmpty && emptyFailure.coverage == nil)
        let data = try report.encoded(), text = String(decoding: data, as: UTF8.self)
        for secret in ["credential-secret", source.sessionID!.uuidString, source.identity!.profileID.uuidString, stream] { #expect(!text.contains(secret)) }
        let restored = try DiagnosticReport.decode(data)
        #expect(restored.environment.appVersion == nil && restored.coverage?.loadedOnly == true && restored.coverage?.currentSource == false && restored.entries.count == 2)
    }
    @Test func unknownJSONFieldsAreDroppedAndInvalidHostStatesRefused() throws {
        let env = DiagnosticEnvironment(platform: .macOS, os: OperatingSystemVersion(majorVersion: 27, minorVersion: 2, patchVersion: 1), appVersion: "0.1.0", buildVersion: "1")
        let report = DiagnosticReport(environment: env, host: DiagnosticHostState(phase: .disconnected, systemStatus: .disconnected, failure: nil, mode: .system), snapshot: nil, current: nil)
        var object = try #require(JSONSerialization.jsonObject(with: report.encoded()) as? [String: Any]); object["rawPayload"] = "credential-secret"
        let decoded = try DiagnosticReport.decode(JSONSerialization.data(withJSONObject: object))
        #expect(!String(decoding: try decoded.encoded(), as: UTF8.self).contains("credential-secret"))
        var host = try #require(object["host"] as? [String: Any]); host["phase"] = "credential-secret"; object["host"] = host
        #expect(throws: (any Error).self) { try DiagnosticReport.decode(JSONSerialization.data(withJSONObject: object)) }
        #expect(throws: TunnelMessageError.oversizedMessage) { try DiagnosticReport.decode(Data(repeating: 0, count: DiagnosticReport.maximumBytes + 1)) }
    }

    @Test func memoryFootprintBackwardCompatibleAndIncludedInIOSSummary() throws {
        let legacyJSON = #"{"phase":"running","sessionID":"00000001-0000-4000-8000-000000000001","identity":{"profileID":"00000002-0000-4000-8000-000000000002","revisionID":"00000003-0000-4000-8000-000000000003"}}"#
        let legacy = try JSONDecoder().decode(ProviderReport.self, from: Data(legacyJSON.utf8))
        #expect(legacy.isReady && legacy.memoryFootprintBytes == nil)

        let withMemory = ProviderReport(phase: .running, sessionID: UUID(), identity: TunnelIdentity(profileID: UUID(), revisionID: UUID()), memoryFootprintBytes: 24 * 1_048_576)
        let decoded = try JSONDecoder().decode(ProviderReport.self, from: JSONEncoder().encode(withMemory))
        #expect(decoded.memoryFootprintBytes == 24 * 1_048_576)

        let iosEnv = DiagnosticEnvironment(platform: .iOS, os: OperatingSystemVersion(majorVersion: 27, minorVersion: 3, patchVersion: 0), appVersion: "0.1.0", buildVersion: "1")
        let report = DiagnosticReport(environment: iosEnv, host: DiagnosticHostState(phase: .connected, systemStatus: .connected, failure: nil, mode: .system), snapshot: nil, current: withMemory)
        #expect(report.clipboardSummary().contains("扩展物理内存: 24.0 MiB / 50.0 MiB"))
    }

    @Test func lifecycleJournalBoundsEntriesSanitizesAndFormatsSummary() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("velune-journal-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        for index in 0..<(TunnelLifecycleJournal.maxEntries + 15) {
            TunnelLifecycleJournal.append(
                TunnelLifecycleEvent(
                    tsMs: 1_700_000_000_000 + Int64(index * 1000),
                    pid: 4321,
                    source: "ext",
                    event: "heartbeat",
                    detail: "tick=\(index)\nsecret",
                    physBytes: 20 * 1_048_576,
                    goAllocBytes: 9 * 1_048_576,
                    goInuseBytes: 12 * 1_048_576,
                    goUnreleasedBytes: 14 * 1_048_576,
                    goroutines: 42,
                    activeConnections: 6,
                    uptimeSec: Int64(index)
                ),
                in: root
            )
        }
        let events = TunnelLifecycleJournal.read(in: root)
        #expect(events.count == TunnelLifecycleJournal.maxEntries)
        #expect(events.last?.detail == "tick=\(TunnelLifecycleJournal.maxEntries + 14)secret")

        let summaryLines = TunnelLifecycleJournal.formatSummaryLines(in: root)
        #expect(summaryLines.count == TunnelLifecycleJournal.maxEntries)
        #expect(summaryLines.last?.contains("phys=20.0M") == true)
        #expect(summaryLines.last?.contains("go=9.0/12.0/14.0M") == true)
        #expect(summaryLines.last?.contains("gr=42") == true)

        let iosEnv = DiagnosticEnvironment(platform: .iOS, os: OperatingSystemVersion(majorVersion: 27, minorVersion: 3, patchVersion: 0), appVersion: "0.1.0", buildVersion: "1")
        let report = DiagnosticReport(environment: iosEnv, host: DiagnosticHostState(phase: .disconnected, systemStatus: .disconnected, failure: nil, mode: .system), snapshot: nil, current: nil, lifecycleTimeline: summaryLines)
        let decoded = try DiagnosticReport.decode(report.encoded())
        #expect(decoded.lifecycleTimeline?.count == TunnelLifecycleJournal.maxEntries)
        #expect(decoded.clipboardSummary().contains("=== 扩展生命周期黑匣子"))

        TunnelLifecycleJournal.clear(in: root)
        #expect(TunnelLifecycleJournal.read(in: root).isEmpty)
    }
}
