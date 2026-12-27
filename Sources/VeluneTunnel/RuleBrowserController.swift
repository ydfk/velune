import Foundation
import Observation

@MainActor @Observable public final class RuleBrowserController {
    public enum Kind: Equatable, Sendable { case scopes, rules(Int) }
    public let kind: Kind
    public private(set) var session: ProviderReport?
    public private(set) var scopes: [CoreRuleScope] = []
    public private(set) var rules: [CoreRule] = []
    public private(set) var scope: CoreRuleScope?
    public private(set) var mode: ProxyMode?
    public private(set) var total = 0
    public private(set) var scopeTotal = 0
    public private(set) var nextOffset: Int?
    public private(set) var readAt: Date?
    public private(set) var loading = false
    public private(set) var failure: String?
    public private(set) var sourceChanged = false
    @ObservationIgnored private let driver: any CoreControlling
    @ObservationIgnored private let expected: ProviderReport?
    @ObservationIgnored private var query = ""
    @ObservationIgnored private var queryRegex = false
    @ObservationIgnored private var generation: UInt64 = 0
    public init(driver: any CoreControlling, kind: Kind, expected: ProviderReport? = nil) {
        self.driver = driver; self.kind = kind; self.expected = expected
    }
    public func bind(_ report: ProviderReport?) {
        let ready = report?.isReady == true ? report : nil
        let changed = expected != nil && !ProviderReport.sameSession(ready, expected)
        let accepted = changed ? nil : ready
        guard !ProviderReport.sameSession(accepted, session) || changed != sourceChanged else { return }
        generation &+= 1; session = accepted; sourceChanged = changed; reset()
        failure = changed ? "运行会话已变化，请返回规则列表重新打开。" : nil; loading = false
    }
    public func suspend() { generation &+= 1; loading = false }
    public func reload(query: String = "", regex: Bool = false) async {
        generation &+= 1
        if self.query != query || self.queryRegex != regex { reset() }
        self.query = query
        self.queryRegex = regex
        guard query.utf8.count <= 128 else { loading = false; failure = "搜索最多支持 128 字节，请缩短后重试。"; return }
        await read(offset: 0, replacing: true)
    }
    public func match(target: String, network: String = "tcp") async -> Result<CoreRuleMatchResult, any Error> {
        guard let session else { return .failure(CoreControlFailure.notRunning) }
        let trimmed = target.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf8.count <= 256 else { return .failure(CoreControlFailure.invalidRequest) }
        let request = CoreControlRequest(.ruleMatch, matchTarget: trimmed, matchNetwork: network)
        do {
            let reply = try await driver.control(request, session: session)
            try reply.validate(for: request)
            guard let result = reply.ruleMatch else { return .failure(TunnelMessageError.invalidMessage) }
            return .success(result)
        } catch {
            return .failure(error)
        }
    }
    public func more() async {
        guard !loading, let nextOffset else { return }; await read(offset: nextOffset, replacing: false)
    }
    private func reset() {
        scopes = []; rules = []; scope = nil; mode = nil; total = 0; scopeTotal = 0; nextOffset = nil; readAt = nil; failure = nil
    }
    private func read(offset: Int, replacing: Bool) async {
        guard let session else { return }
        let token = generation
        loading = true; failure = nil
        defer { if token == generation { loading = false } }
        let request: CoreControlRequest
        switch kind {
        case .scopes: request = CoreControlRequest(.ruleScopes, query: query, offset: offset, limit: 16)
        case .rules(let scope): request = CoreControlRequest(.rules, query: query, queryRegex: queryRegex && !query.isEmpty ? true : nil, offset: offset, limit: 32, ruleScope: scope)
        }
        do {
            let reply = try await driver.control(request, session: session); try Task.checkCancellation()
            guard generation == token, self.session == session else { return }; try reply.validate(for: request)
            switch kind {
            case .scopes:
                guard let page = reply.ruleScopes else { throw TunnelMessageError.invalidMessage }
                if !replacing {
                    guard total == page.total, scopeTotal == page.scopeTotal, (page.items.first?.id ?? Int.max) > (scopes.last?.id ?? -1) else { throw TunnelMessageError.invalidMessage }
                }
                scopes = replacing ? page.items : scopes + page.items; total = page.total; scopeTotal = page.scopeTotal; nextOffset = page.nextOffset
            case .rules:
                guard let page = reply.rules else { throw TunnelMessageError.invalidMessage }
                if !replacing {
                    guard total == page.total, scope == page.scope, (page.items.first?.index ?? Int.max) > (rules.last?.index ?? -1) else { throw TunnelMessageError.invalidMessage }
                }
                rules = replacing ? page.items : rules + page.items; scope = page.scope; total = page.total; mode = page.mode; nextOffset = page.nextOffset
            }
            readAt = Date()
        } catch is CancellationError { return }
        catch { if generation == token { failure = Self.message(error, regex: queryRegex) } }
    }
    nonisolated public static func message(_ error: any Error, regex: Bool = false) -> String {
        switch error as? CoreControlFailure {
        case .notRunning: "运行会话已结束，请重新连接后打开。"
        case .notFound: "未找到此规则列表或条目，请返回刷新。"
        case .invalidRequest: regex ? "正则表达式无效或搜索内容过长，请检查后重试。" : "读取参数未被接受，请返回刷新。"
        case .busy: "内核正在处理其他操作，请稍后刷新。"
        default: "未能读取规则，请刷新重试。"
        }
    }
}
