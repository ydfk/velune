import Foundation
import Testing
@testable import VeluneConfiguration

private let frozenProviderID = String(repeating: "a", count: 64) + ".dat"
private func frozenBinding() -> PreparedRuleBinding { PreparedRuleBinding(profileID: UUID(), sourceRevisionID: UUID(), preparedRevisionID: UUID()) }
@MainActor private final class FrozenReaderFixture: PreparedRuleProviding {
    var failure: ProfileResourceFailure?
    var wrongIdentity = false
    var holdNext = false
    var requests: [ResourceRuleQuery] = []
    var active = 0
    var peak = 0
    private var held: CheckedContinuation<Void, Never>?
    private var waiter: CheckedContinuation<Void, Never>?
    func waitForRead() async { if held != nil { return }; await withCheckedContinuation { waiter = $0 } }
    func release() { held?.resume(); held = nil }
    func readPreparedRules(_ binding: PreparedRuleBinding, query: ResourceRuleQuery) async throws -> FrozenRuleReply {
        requests.append(query); active += 1; peak = max(peak, active); defer { active -= 1 }
        if holdNext { holdNext = false; await withCheckedContinuation { held = $0; waiter?.resume(); waiter = nil } }
        if let failure { throw failure }
        let identifier = wrongIdentity ? String(repeating: "b", count: 64) + ".dat" : query.providerID
        if query.action == .text {
            let count = min(1024, 2050 - query.offset), next = query.offset + count
            return FrozenRuleReply(schemaVersion: 1, providerID: identifier, page: nil,
                text: FrozenRuleText(memberIndex: query.memberIndex!, offset: query.offset, totalBytes: 2050, text: String(repeating: "x", count: count), nextOffset: next < 2050 ? next : nil))
        }
        let indices = query.query.isEmpty ? Array(0..<40) : query.query == "find" ? [39] : []
        let remaining = Array(indices.dropFirst(query.offset).prefix(query.limit)), next = query.offset + remaining.count
        return FrozenRuleReply(schemaVersion: 1, providerID: identifier,
            page: FrozenRulePage(items: remaining.map { FrozenRuleMember(index: $0, preview: "rule-\($0)", truncated: false, totalBytes: "rule-\($0)".utf8.count) }, total: indices.count, memberTotal: 40, nextOffset: next < indices.count ? next : nil), text: nil)
    }
}
@MainActor struct PreparedRuleControllerTests {
    @Test func boundedPagesSearchAndBackwardNavigationKeepOriginalIndices() async {
        let reader = FrozenReaderFixture()
        let actual = PreparedRuleController(provider: reader, binding: frozenBinding(), providerID: frozenProviderID, expectedCount: 40)
        await actual.reload(); #expect(actual.page?.items.count == 16 && actual.offset == 0)
        await actual.next(); #expect(actual.page?.items.first?.index == 16 && actual.page?.items.count == 16 && actual.canGoBack)
        await actual.next(); #expect(actual.page?.items.first?.index == 32 && !actual.canGoNext)
        await actual.back(); #expect(actual.offset == 16 && actual.page?.items.first?.index == 16)
        actual.close(); await actual.resume(); #expect(actual.offset == 16 && actual.page?.items.first?.index == 16 && actual.canGoBack)
        await actual.reload(query: "find"); #expect(actual.page?.total == 1 && actual.page?.items.first?.index == 39 && !actual.canGoBack)
        await actual.reload(query: "absent"); #expect(actual.page?.items.isEmpty == true && actual.readAt != nil && actual.failure == nil)
    }
    @Test func textRangesAreBoundedAndFailureRetainsLastSuccessfulRange() async {
        let reader = FrozenReaderFixture()
        let actual = PreparedRuleController(provider: reader, binding: frozenBinding(), providerID: frozenProviderID, kind: .text(index: 2, bytes: 2050))
        await actual.reload(); #expect(actual.text?.text.utf8.count == 1024 && actual.offset == 0)
        await actual.next(); #expect(actual.offset == 1024 && actual.canGoBack)
        let last = actual.text, date = actual.readAt; reader.failure = .unavailable
        await actual.next(); #expect(actual.text == last && actual.readAt == date && actual.failure != nil)
        reader.failure = nil; await actual.next(); #expect(actual.offset == 2048 && actual.text?.text == "xx" && !actual.canGoNext)
        await actual.back(); #expect(actual.offset == 1024)
    }
    @Test func versionFailuresClearDataAndDoNotAutomaticallySwitchPreparation() async {
        for reason in [ProfileResourceFailure.preparationChanged, .attachmentChanged, .sourceChanged, .notFound] {
            let reader = FrozenReaderFixture(), binding = frozenBinding()
            let model = PreparedRuleController(provider: reader, binding: binding, providerID: frozenProviderID)
            await model.reload(); reader.failure = reason; await model.next()
            #expect(model.stale && model.page == nil && model.text == nil && model.readAt == nil && model.binding == binding)
            let calls = reader.requests.count; await model.reload(); #expect(reader.requests.count == calls)
        }
    }
    @Test func badIdentityAndInvalidNewSearchCannotInventSuccess() async {
        let reader = FrozenReaderFixture()
        let actual = PreparedRuleController(provider: reader, binding: frozenBinding(), providerID: frozenProviderID)
        await actual.reload(); let old = actual.page; reader.wrongIdentity = true
        await actual.next(); #expect(actual.page == old && actual.failure != nil && actual.offset == 0)
        let calls = reader.requests.count; actual.changeQuery("\u{202e}")
        #expect(actual.page == nil && actual.readAt == nil)
        await actual.resume(query: "\u{202e}")
        #expect(actual.page == nil && actual.readAt == nil && actual.failure?.contains("256") == true && reader.requests.count == calls)
    }
    @Test func rapidSearchCancelsAndDrainsBeforeStartingNextRead() async {
        let reader = FrozenReaderFixture(); reader.holdNext = true
        let model = PreparedRuleController(provider: reader, binding: frozenBinding(), providerID: frozenProviderID)
        let first = Task { await model.reload() }; await reader.waitForRead()
        let next = Task { await model.reload(query: "find") }; await Task.yield()
        reader.release(); await first.value; await next.value
        #expect(model.page?.items.first?.index == 39 && model.page?.total == 1 && reader.peak == 1 && !model.loading)
    }
    @Test func closedPageIgnoresLateResultEvenIfReaderIgnoresCancellation() async {
        let reader = FrozenReaderFixture(); reader.holdNext = true
        let model = PreparedRuleController(provider: reader, binding: frozenBinding(), providerID: frozenProviderID)
        let first = Task { await model.reload() }; await reader.waitForRead(); model.close(); reader.release(); await first.value
        #expect(model.page == nil && model.readAt == nil && !model.loading)
    }
}
@MainActor struct PreparedRuleQueueTests {
    @Test func newestPendingReadWinsWithoutInterruptingActiveOwner() async throws {
        let queue = PreparedRuleReadQueue(), reader = FrozenReaderFixture(), binding = frozenBinding()
        reader.holdNext = true
        let active = Task { try await queue.perform { try await reader.readPreparedRules(binding, query: ResourceRuleQuery(providerID: frozenProviderID)) } }
        await reader.waitForRead()
        let superseded = Task { try await queue.perform { try await reader.readPreparedRules(binding, query: ResourceRuleQuery(providerID: frozenProviderID, query: "absent")) } }
        try await Task.sleep(for: .milliseconds(20))
        let latest = Task { try await queue.perform { try await reader.readPreparedRules(binding, query: ResourceRuleQuery(providerID: frozenProviderID, query: "find")) } }
        try await Task.sleep(for: .milliseconds(20)); reader.release()
        #expect(try await active.value.page?.total == 40)
        do { _ = try await superseded.value; Issue.record("被取代的等待请求仍执行") } catch is CancellationError {}
        #expect(try await latest.value.page?.total == 1)
        #expect(reader.requests.count == 2 && reader.peak == 1)
    }
    @Test func cancellationDrainsUncooperativeOperationBeforeNextOwner() async throws {
        let queue = PreparedRuleReadQueue(), reader = FrozenReaderFixture(), binding = frozenBinding(); reader.holdNext = true
        let active = Task { try await queue.perform { try await reader.readPreparedRules(binding, query: ResourceRuleQuery(providerID: frozenProviderID)) } }
        await reader.waitForRead(); active.cancel()
        let next = Task { try await queue.perform { try await reader.readPreparedRules(binding, query: ResourceRuleQuery(providerID: frozenProviderID, query: "find")) } }
        try await Task.sleep(for: .milliseconds(20)); #expect(reader.active == 1 && reader.requests.count == 1)
        reader.release()
        do { _ = try await active.value; Issue.record("取消回执仍被确认") } catch is CancellationError {}
        #expect(try await next.value.page?.total == 1); #expect(reader.peak == 1)
    }
}
