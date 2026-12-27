import Foundation
import Observation

@MainActor @Observable public final class RuleTextController {
    public let scopeID: Int
    public let ruleIndex: Int?
    public let field: CoreRuleField
    public private(set) var page: CoreRuleTextPage?
    public private(set) var loading = false
    public private(set) var failure: String?
    public private(set) var active = false
    public var canGoBack: Bool { !previous.isEmpty }
    @ObservationIgnored private let driver: any CoreControlling
    @ObservationIgnored private let expected: ProviderReport
    @ObservationIgnored private var previous: [Int] = []
    @ObservationIgnored private var generation: UInt64 = 0
    public init(driver: any CoreControlling, expected: ProviderReport, scopeID: Int, ruleIndex: Int?, field: CoreRuleField) {
        self.driver = driver; self.expected = expected; self.scopeID = scopeID; self.ruleIndex = ruleIndex; self.field = field
    }
    public func bind(_ current: ProviderReport?) {
        let accepts = ProviderReport.sameSession(current, expected) && current?.isReady == true
        guard accepts != active || (!accepts && failure == nil) else { return }
        generation &+= 1; active = accepts; loading = false; page = nil; previous = []
        failure = accepts ? nil : "运行会话已变化，请返回规则列表重新打开。"
    }
    public func suspend() { generation &+= 1; loading = false }
    public func reload() async { await read(offset: page?.offset ?? 0, change: .stay) }
    public func next() async {
        guard !loading, let next = page?.nextOffset else { return }; await read(offset: next, change: .forward)
    }
    public func back() async {
        guard !loading, let offset = previous.last else { return }; await read(offset: offset, change: .backward)
    }
    private enum Change { case stay, forward, backward }
    private func read(offset: Int, change: Change) async {
        guard active else { return }
        generation &+= 1; let token = generation
        loading = true; failure = nil
        defer { if generation == token { loading = false } }
        do {
            let request = CoreControlRequest(.ruleText, offset: offset, ruleScope: scopeID, ruleIndex: ruleIndex, ruleField: field)
            let reply = try await driver.control(request, session: expected); try Task.checkCancellation()
            guard generation == token, active else { return }; try reply.validate(for: request)
            guard let value = reply.ruleText else { throw TunnelMessageError.invalidMessage }
            if let page { guard value.totalBytes == page.totalBytes else { throw TunnelMessageError.invalidMessage } }
            switch change { case .forward: if let page { previous.append(page.offset) }; case .backward: _ = previous.popLast(); case .stay: break }
            page = value
        } catch is CancellationError { return }
        catch { if generation == token { failure = RuleBrowserController.message(error) } }
    }
}
