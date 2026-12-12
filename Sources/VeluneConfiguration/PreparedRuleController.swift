import Foundation
import Observation

@MainActor @Observable public final class PreparedRuleController {
    public enum Kind: Equatable, Sendable { case list, text(index: Int, bytes: Int) }
    public let binding: PreparedRuleBinding
    public let providerID: String
    public let kind: Kind
    public private(set) var page: FrozenRulePage?
    public private(set) var text: FrozenRuleText?
    public private(set) var readAt: Date?
    public private(set) var loading = false
    public private(set) var stale = false
    public private(set) var failure: String?
    public var canGoBack: Bool { !previous.isEmpty }
    public var canGoNext: Bool { (page?.nextOffset ?? text?.nextOffset) != nil }
    public var offset: Int { currentOffset }
    @ObservationIgnored private let provider: any PreparedRuleProviding
    @ObservationIgnored private let expectedCount: Int?
    @ObservationIgnored private var query = ""
    @ObservationIgnored private var previous: [Int] = []
    @ObservationIgnored private var currentOffset = 0
    @ObservationIgnored private var generation: UInt64 = 0
    @ObservationIgnored private var operation: Task<FrozenRuleReply, any Error>?
    public init(provider: any PreparedRuleProviding, binding: PreparedRuleBinding, providerID: String, kind: Kind = .list, expectedCount: Int? = nil) {
        self.provider = provider; self.binding = binding; self.providerID = providerID; self.kind = kind; self.expectedCount = expectedCount
    }
    public func close() { generation &+= 1; operation?.cancel(); loading = false }
    public func cancelRead() { guard loading else { return }; close(); failure = "读取已取消，可重新读取当前页。" }
    public func resume(query: String = "") async {
        guard !stale else { return }
        if kind == .list, self.query != query { await reload(query: query) }
        else { await read(offset: currentOffset, change: .stay) }
    }
    public func changeQuery(_ query: String) {
        guard kind == .list, self.query != query else { return }
        close(); reset(); self.query = query
    }
    public func reload(query: String = "") async {
        guard !stale else { return }
        if kind == .list { changeQuery(query) }
        await read(offset: kind == .list ? 0 : currentOffset, change: kind == .list ? .restart : .stay)
    }
    public func next() async {
        guard !loading, !stale, let next = page?.nextOffset ?? text?.nextOffset else { return }
        await read(offset: next, change: .forward)
    }
    public func back() async {
        guard !loading, !stale, let offset = previous.last else { return }; await read(offset: offset, change: .backward)
    }
    private func reset() { page = nil; text = nil; readAt = nil; previous = []; currentOffset = 0; failure = nil }
    private enum Change { case restart, stay, forward, backward }
    private func read(offset: Int, change: Change) async {
        generation &+= 1; let ticket = generation
        let preceding = operation; preceding?.cancel()
        loading = true; failure = nil
        defer { if generation == ticket { loading = false; operation = nil } }
        if let preceding { _ = await preceding.result }
        guard generation == ticket, !stale, !Task.isCancelled else { return }
        let request: ResourceRuleQuery
        switch kind {
        case .list: request = ResourceRuleQuery(providerID: providerID, query: query, offset: offset)
        case .text(let index, _): request = ResourceRuleQuery(action: .text, providerID: providerID, offset: offset, limit: 0, memberIndex: index)
        }
        do {
            do { try request.validate() } catch { failure = "搜索最多支持 256 字节，且不能包含不可见控制字符；请检查输入后重试。"; return }
            let provider = provider, binding = binding
            let task = Task { try await provider.readPreparedRules(binding, query: request) }
            operation = task
            let reply = try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
            try Task.checkCancellation()
            guard generation == ticket else { return }
            try reply.validate(for: request)
            switch kind {
            case .list:
                guard let value = reply.page,
                      expectedCount.map({ $0 == value.memberTotal }) != false,
                      page.map({ $0.total == value.total && $0.memberTotal == value.memberTotal }) != false else { throw PreparationCacheError.invalidEntry }
                page = value
            case .text(_, let bytes):
                guard let value = reply.text, value.totalBytes == bytes else { throw PreparationCacheError.invalidEntry }
                text = value
            }
            switch change { case .restart: previous = []; case .stay: break; case .forward: previous.append(currentOffset); case .backward: _ = previous.popLast() }
            currentOffset = offset; readAt = Date()
        } catch {
            guard generation == ticket else { return }
            let reason = error as? ProfileResourceFailure ?? (error is CancellationError ? .cancelled : .invalidResource)
            if [.sourceChanged, .preparationChanged, .attachmentChanged, .notFound].contains(reason) { reset(); stale = true }
            failure = reason.message
        }
    }
}
