import Foundation
import Testing
@testable import VeluneTunnel

private let mainScope = CoreRuleScope(id: 0, name: "", ruleCount: 3, truncated: false)
private let subScope = CoreRuleScope(id: 1, name: "工作", ruleCount: 1, truncated: false)
private func rule(_ index: Int, type: String = "DomainSuffix", sub: Int? = nil) -> CoreRule {
    CoreRule(index: index, type: type, payload: "route-\(index).velune.test", target: "DIRECT", truncated: false, subScopeID: sub, disabled: false, hitCount: 0)
}
private func scopeReply(_ items: [CoreRuleScope], total: Int = 2, next: Int? = nil) -> CoreControlReply {
    CoreControlReply(ruleScopes: CoreRuleScopePage(items: items, total: total, scopeTotal: 2, nextOffset: next))
}
private func rulesReply(_ items: [CoreRule], total: Int = 3, next: Int? = nil, scope: CoreRuleScope = mainScope) -> CoreControlReply {
    CoreControlReply(rules: CoreRulePage(scope: scope, items: items, total: total, mode: .rule, nextOffset: next))
}
private func textReply(_ text: String, offset: Int = 0, total: Int = 4, next: Int? = nil) -> CoreControlReply {
    CoreControlReply(ruleText: CoreRuleTextPage(scopeID: 0, ruleIndex: 0, field: .payload, offset: offset, totalBytes: total, text: text, nextOffset: next))
}
struct RuleCodecTests {
    @Test func scopesRequireMainEntryUniqueOrderAndCompletePages() throws {
        try scopeReply([mainScope], next: 1).validate(for: CoreControlRequest(.ruleScopes, limit: 1))
        try scopeReply([subScope]).validate(for: CoreControlRequest(.ruleScopes, offset: 1))
        for invalid in [scopeReply([subScope], total: 1), scopeReply([mainScope, mainScope]), scopeReply([]), scopeReply([mainScope], next: 0)] {
            #expect(throws: TunnelMessageError.invalidMessage) { try invalid.validate(for: CoreControlRequest(.ruleScopes)) }
        }
    }
    @Test func rulePagesRejectCrossScopeOutOfOrderAndInventedCodes() throws {
        let request = CoreControlRequest(.rules, limit: 2)
        try rulesReply([rule(0), rule(1)], next: 2).validate(for: request)
        for invalid in [rulesReply([rule(1), rule(0)], next: 2), rulesReply([rule(3)], total: 1), rulesReply([rule(0, type: "credential-secret")], total: 1), rulesReply([rule(0)], total: 1, scope: subScope), rulesReply([rule(0, type: "SubRules")], total: 1), rulesReply([rule(0, sub: 0)], total: 1)] {
            #expect(throws: TunnelMessageError.invalidMessage) { try invalid.validate(for: request) }
        }
        let bytes = try JSONEncoder().encode(rulesReply([rule(0), rule(1), rule(2)]))
        #expect(try CoreControlCodec.reply(from: bytes, matching: CoreControlRequest(.rules)).rules?.items.count == 3)
        #expect(throws: CoreControlFailure.invalidRequest) { try CoreControlCodec.encode(CoreControlRequest(.ruleText, ruleIndex: 0, ruleField: .scopeName)) }
        #expect(throws: CoreControlFailure.invalidRequest) { try CoreControlCodec.encode(CoreControlRequest(.rules, ruleScope: -1)) }
    }
    @Test func textChunksRequireExactFieldByteCursorAndLosslessEnd() throws {
        try textReply("长", total: 4, next: 3).validate(for: CoreControlRequest(.ruleText, ruleIndex: 0, ruleField: .payload))
        try textReply("x", offset: 3).validate(for: CoreControlRequest(.ruleText, offset: 3, ruleIndex: 0, ruleField: .payload))
        for invalid in [textReply("长", total: 4), textReply("长", next: 2), textReply("", total: Int.max, next: 1), textReply("x", offset: Int.max, total: Int.max)] {
            #expect(throws: TunnelMessageError.invalidMessage) { try invalid.validate(for: CoreControlRequest(.ruleText, ruleIndex: 0, ruleField: .payload)) }
        }
        #expect(throws: TunnelMessageError.invalidMessage) {
            try textReply("abcd").validate(for: CoreControlRequest(.ruleText, ruleIndex: 0, ruleField: .target))
        }
        let display = try #require(textReply("\u{202e}\0", total: 4).ruleText)
        #expect(display.displayText == "\\u{202e}\\u{0}" && display.text == "\u{202e}\0")
    }
}
@MainActor private final class RuleDriver: CoreControlling {
    var reply = scopeReply([mainScope], next: 1)
    var blocked = false
    var requests: [CoreControlRequest] = []
    private var pending: CheckedContinuation<CoreControlReply, any Error>?
    private var waiting: CheckedContinuation<Void, Never>?
    func control(_ request: CoreControlRequest, session: ProviderReport) async throws -> CoreControlReply {
        requests.append(request)
        if blocked { blocked = false; return try await withCheckedThrowingContinuation { pending = $0; waiting?.resume(); waiting = nil } }
        return reply
    }
    func wait() async { if pending != nil { return }; await withCheckedContinuation { waiting = $0 } }
    func answer(_ value: CoreControlReply) { pending?.resume(returning: value); pending = nil }
}
@MainActor private func ruleSource() -> ProviderReport {
    ProviderReport(phase: .running, sessionID: UUID(), identity: TunnelIdentity(profileID: UUID(), revisionID: UUID()))
}
@Suite(.timeLimit(.minutes(1))) @MainActor struct RuleBrowserTests {
    @Test func pagesPreserveOrderAndFailedNewSearchCannotShowOldResults() async {
        let driver = RuleDriver(), model = RuleBrowserController(driver: driver, kind: .scopes)
        model.bind(ruleSource()); await model.reload()
        driver.reply = scopeReply([subScope]); await model.more()
        #expect(model.scopes.map(\.id) == [0, 1] && driver.requests.last?.offset == 1)
        driver.reply = CoreControlReply(error: .operationFailed); await model.reload()
        #expect(model.scopes.count == 2 && model.failure != nil && model.readAt != nil)
        await model.reload(query: "new-search")
        #expect(model.scopes.isEmpty && model.readAt == nil && model.failure != nil)
        let count = driver.requests.count; await model.reload(query: String(repeating: "长", count: 50))
        #expect(driver.requests.count == count && model.failure?.contains("128") == true)
    }
    @Test func fixedSourceAndGenerationFenceRejectOldReadsAndChangedScopes() async {
        let driver = RuleDriver(), source = ruleSource(), model = RuleBrowserController(driver: driver, kind: .rules(0), expected: ruleSource())
        model.bind(source); await model.reload(); #expect(driver.requests.isEmpty && model.sourceChanged)
        let current = RuleBrowserController(driver: driver, kind: .rules(0), expected: source)
        current.bind(source); driver.reply = rulesReply([rule(0)], next: 1); await current.reload()
        driver.reply = rulesReply([rule(0)], next: 2); await current.more()
        #expect(current.rules.count == 1 && current.failure != nil)
        driver.blocked = true; let task = Task { await current.reload() }; await driver.wait()
        current.bind(ruleSource()); driver.answer(rulesReply([rule(0)], next: 1)); await task.value
        #expect(current.rules.isEmpty && current.readAt == nil && current.sourceChanged)
    }
    @Test func textNextBackFailureAndSourceChangeKeepOneChunkOnly() async {
        let driver = RuleDriver(), source = ruleSource()
        let model = RuleTextController(driver: driver, expected: source, scopeID: 0, ruleIndex: 0, field: .payload)
        model.bind(source); driver.reply = textReply("长", next: 3); await model.reload()
        driver.reply = CoreControlReply(error: .operationFailed); await model.next()
        #expect(model.page?.text == "长" && !model.canGoBack && model.failure != nil)
        driver.reply = textReply("x", offset: 3); await model.next()
        #expect(model.page?.text == "x" && model.canGoBack && driver.requests.last?.offset == 3)
        driver.reply = textReply("长", next: 3); await model.back()
        #expect(model.page?.offset == 0 && !model.canGoBack)
        model.bind(nil); #expect(model.page == nil && model.failure != nil && !model.active)
    }
    @Test func textLateRepliesCannotRepopulateClosedOrRetiredView() async {
        let driver = RuleDriver(), source = ruleSource()
        let model = RuleTextController(driver: driver, expected: source, scopeID: 0, ruleIndex: 0, field: .payload)
        model.bind(nil); #expect(model.failure != nil)
        model.bind(source); driver.blocked = true
        let task = Task { await model.reload() }; await driver.wait(); model.suspend(); driver.answer(textReply("abcd")); await task.value
        #expect(model.page == nil && !model.loading)
        driver.blocked = true
        let next = Task { await model.reload() }; await driver.wait(); model.bind(ruleSource()); driver.answer(textReply("abcd")); await next.value
        #expect(model.page == nil && !model.active && model.failure != nil)
    }
}
