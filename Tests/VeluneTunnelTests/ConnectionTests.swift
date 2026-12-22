import Foundation
import Testing
@testable import VeluneTunnel

private func item(_ number: Int) -> CoreConnection {
    CoreConnection(id: String(format: "%08x-0000-4000-8000-000000000001", number), network: "tcp", source: "198.18.0.10:40000",
        destination: "echo.velune.test:443", rule: "Match", rulePayload: "", chains: ["DIRECT"], startedAtMilliseconds: 1000, upload: 2, download: 3)
}
private func page(_ items: [CoreConnection], next: String? = nil) -> CoreControlReply {
    CoreControlReply(connections: CoreConnectionPage(items: items, total: next == nil ? items.count : max(4, items.count + 1), activeTotal: 4, nextCursor: next, upload: 10, download: 20))
}
struct ConnectionCodecTests {
    @Test func invalidCursorAndUnmatchedCloseAreRejected() throws {
        #expect(throws: CoreControlFailure.invalidRequest) { try CoreControlCodec.encode(CoreControlRequest(.connections, connectionCursor: "bad")) }
        #expect(throws: CoreControlFailure.invalidRequest) { try CoreControlCodec.encode(CoreControlRequest(.closeConnection)) }
        #expect(throws: TunnelMessageError.invalidMessage) { try CoreControlReply(closedConnectionID: item(2).id).validate(for: CoreControlRequest(.closeConnection, connectionID: item(1).id)) }
        try CoreControlReply(closedConnectionID: item(1).id).validate(for: CoreControlRequest(.closeConnection, connectionID: item(1).id))
    }
    @Test func connectionPagesRejectDuplicateBackwardCursorAndWrongShape() throws {
        let request = CoreControlRequest(.connections, limit: 2)
        try page([item(1), item(2)], next: item(2).id).validate(for: request)
        for invalid in [page([item(1), item(1)]), page([item(2), item(1)]), page([item(1)], next: item(2).id), CoreControlReply(mode: .rule)] {
            #expect(throws: TunnelMessageError.invalidMessage) { try invalid.validate(for: request) }
        }
        #expect(throws: TunnelMessageError.invalidMessage) { try page([item(1)]).validate(for: CoreControlRequest(.connections, connectionCursor: item(2).id)) }
        for invalid in [CoreConnectionPage(items: [], total: 1, activeTotal: 1, upload: 0, download: 0),
                        CoreConnectionPage(items: [item(1)], total: 1, activeTotal: 1, nextCursor: item(1).id, upload: 0, download: 0)] {
            #expect(throws: TunnelMessageError.invalidMessage) { try CoreControlReply(connections: invalid).validate(for: request) }
        }
        let data = try JSONEncoder().encode(page([item(1)]))
        #expect(try CoreControlCodec.reply(from: data, matching: request).connections?.items == [item(1)])
    }
    @Test func connectionFieldsAreBoundedAndCountersCannotBeNegative() {
        let huge = CoreConnection(id: item(1).id, network: "tcp", source: "", destination: String(repeating: "a", count: 257), rule: "", rulePayload: "", chains: [], startedAtMilliseconds: 0, upload: 0, download: 0)
        #expect(!huge.isValid)
        #expect(throws: TunnelMessageError.invalidMessage) { try CoreControlReply(connections: CoreConnectionPage(items: [], total: 0, activeTotal: 0, upload: -1, download: 0)).validate(for: CoreControlRequest(.connections)) }
    }
}
@MainActor private final class ConnectionDriver: CoreControlling {
    var reply = page([item(1)], next: item(1).id)
    var blocked = false
    private var pending: CheckedContinuation<CoreControlReply, any Error>?
    private var waiter: CheckedContinuation<Void, Never>?
    var calls: [CoreControlRequest] = []
    func control(_ request: CoreControlRequest, session: ProviderReport) async throws -> CoreControlReply {
        calls.append(request)
        if blocked { blocked = false; return try await withCheckedThrowingContinuation { pending = $0; waiter?.resume(); waiter = nil } }
        return reply
    }
    func wait() async { if pending != nil { return }; await withCheckedContinuation { waiter = $0 } }
    func answer(_ value: CoreControlReply) { pending?.resume(returning: value); pending = nil }
}
@Suite(.timeLimit(.minutes(1))) @MainActor struct ConnectionControllerTests {
    private func session() -> ProviderReport { ProviderReport(phase: .running, sessionID: UUID(), identity: TunnelIdentity(profileID: UUID(), revisionID: UUID())) }
    @Test func pagesAdvanceAndCloseRequiresCapturedSessionAndAcknowledgement() async {
        let driver = ConnectionDriver(), model = ConnectionController(driver: driver), original = session()
        model.bind(original); await model.reload(query: "echo")
        driver.reply = page([item(2)])
        await model.loadMore()
        #expect(model.items == [item(1), item(2)] && driver.calls.last?.connectionCursor == item(1).id)
        let calls = driver.calls.count
        #expect(await model.close(item(1).id, expectedSession: session()) == false && driver.calls.count == calls)
        driver.reply = CoreControlReply(closedConnectionID: item(2).id)
        #expect(await model.close(item(1).id, expectedSession: original) == false && model.items.count == 2)
        driver.reply = CoreControlReply(closedConnectionID: item(1).id)
        #expect(await model.close(item(1).id, expectedSession: original) && model.items == [item(2)])
    }
    @Test func oldReadCannotPopulateNewSessionOrClosedView() async {
        let driver = ConnectionDriver(), model = ConnectionController(driver: driver)
        model.bind(session()); driver.blocked = true
        let work = Task { await model.reload() }; await driver.wait()
        model.bind(session()); driver.answer(page([item(1)])); await work.value
        #expect(model.items.isEmpty && model.page == nil && !model.loading)
        driver.blocked = true
        let next = Task { await model.reload() }; await driver.wait()
        model.suspend(); driver.answer(page([item(2)])); await next.value
        #expect(model.items.isEmpty && !model.loading)
    }
    @Test func failedRefreshKeepsLastReportAndOldCloseCannotChangeNewSession() async {
        let driver = ConnectionDriver(), model = ConnectionController(driver: driver), original = session()
        model.bind(original); await model.reload(); driver.reply = CoreControlReply(error: .operationFailed)
        await model.reload(); #expect(model.items == [item(1)] && model.failure != nil && model.readAt != nil)
        driver.blocked = true
        let closing = Task { await model.close(item(1).id, expectedSession: original) }; await driver.wait()
        model.bind(session()); driver.answer(CoreControlReply(closedConnectionID: item(1).id))
        #expect(await closing.value == false && model.items.isEmpty && !model.mutating && model.failure == nil)
    }
}

@Test func activityRatesRequireContinuousSamples() {
    func sample(_ total: Int64, _ time: TimeInterval, after previous: ActivitySample? = nil) -> ActivitySample {
        let page = CoreConnectionPage(items: [], total: 0, activeTotal: 3, upload: total / 2, download: total)
        return ActivitySample(page: page, uptime: time, previous: previous)
    }
    let initial = sample(100, 1)
    #expect(initial.upRate == nil)
    let next = sample(300, 3, after: initial)
    #expect(next.count == 3 && next.upRate == 50 && next.downRate == 100)
    #expect(sample(10, 5, after: next).downRate == nil)
    #expect(sample(400, 20, after: next).upRate == nil)
    #expect(sample(400, 3, after: next).upRate == nil)
    #expect(sample(300, 5, after: next).downRate == 0)
}
