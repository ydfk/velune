import Foundation
import Observation

@MainActor @Observable public final class ProfileRevisionController {
    public private(set) var record: ProfileRecord?
    public var draft = "" { didSet { if draft != oldValue || !draft.utf8.elementsEqual(oldValue.utf8) { validationIssue = nil } } }
    public var allowUnpreparedResources = false
    public var forceUpdate = false
    public private(set) var loaded = false
    public private(set) var busy = false
    public private(set) var cancelling = false
    public private(set) var stale = false
    public private(set) var needsRecheck = false
    public private(set) var validationIssue: ConfigurationIssue?
    public private(set) var failure: String?
    public private(set) var notice: String?
    public var dirty: Bool { loaded && record?.source == .local && !draft.utf8.elementsEqual(baseline.utf8) }
    public var canSubmit: Bool { loaded && !busy && !stale && !needsRecheck && (record?.source == .subscription || dirty) }
    @ObservationIgnored private let library: ProfileLibrary
    @ObservationIgnored private var baseline = ""
    @ObservationIgnored private var generation: UInt64 = 0
    @ObservationIgnored private var operation: Task<ProfileRevisionDocument, any Error>?
    public init(library: ProfileLibrary) { self.library = library }

    public func bind(_ current: ProfileRecord) async {
        if let record {
            if record.id != current.id || record.revisionID != current.revisionID || record.source != current.source {
                invalidateSource()
            }
            return
        }
        _ = await load(current, requireExpected: true)
    }
    public func invalidateSource(removed: Bool = false) {
        generation &+= 1; operation?.cancel(); busy = false; cancelling = false; stale = true; notice = nil; validationIssue = nil
        failure = removed ? "配置已移除，尚未保存的文本仍保留，可先复制文本。" : "源版本已变化，尚未保存的文本仍保留。请先复制文本，再重新读取原文。"
    }
    public func close() {
        if busy { needsRecheck = true; notice = nil; failure = "操作已取消，请重新读取原文核对结果；已提交的更改可能仍保留。" }
        generation &+= 1; operation?.cancel(); busy = false; cancelling = false
    }
    public func cancel() {
        guard busy, !cancelling else { return }
        cancelling = true; needsRecheck = true; notice = nil
        failure = "正在取消，请等待操作结束；已提交的更改可能仍保留。"
        operation?.cancel()
    }
    @discardableResult public func reload(_ current: ProfileRecord) async -> Bool { await load(current, requireExpected: false) }
    private func load(_ current: ProfileRecord, requireExpected: Bool) async -> Bool {
        let library = library
        return await run {
            let document = try await library.revisionDocument(for: current.id)
            guard !requireExpected || (document.record.revisionID == current.revisionID && document.record.source == current.source) else {
                throw ProfileLibraryError.revisionConflict
            }
            return document
        }
    }
    @discardableResult public func submit() async -> Bool {
        guard canSubmit, let record else { return false }
        let library = library, text = draft, deferred = allowUnpreparedResources, force = forceUpdate
        return await run(mutation: true, deferred: deferred) {
            let saved: ProfileRecord
            if record.source == .local {
                saved = try await library.editLocal(record.id, content: Data(text.utf8), expectedRevisionID: record.revisionID,
                                                    allowUnpreparedResources: deferred)
            } else {
                saved = try await library.updateSubscription(record.id, force: force, expectedRevisionID: record.revisionID,
                                                              allowUnpreparedResources: deferred)
            }
            let document = try await library.revisionDocument(for: record.id)
            guard document.record.revisionID == saved.revisionID, document.record.source == saved.source else {
                throw ProfileLibraryError.revisionConflict
            }
            return document
        }
    }
    private func run(mutation: Bool = false, deferred: Bool = false,
                     _ work: @escaping @Sendable () async throws -> ProfileRevisionDocument) async -> Bool {
        generation &+= 1; let ticket = generation, previousRevision = record?.revisionID
        let previous = operation; previous?.cancel()
        busy = true; cancelling = false; failure = nil; notice = nil; validationIssue = nil
        defer { if generation == ticket { busy = false; cancelling = false; operation = nil } }
        if let previous { _ = await previous.result }
        guard generation == ticket, !Task.isCancelled else { return false }
        let task = Task { try await work() }; operation = task
        do {
            let document = try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
            try Task.checkCancellation()
            guard generation == ticket else { return false }
            guard let text = String(data: document.content, encoding: .utf8) else { throw ProfileLibraryError.invalidContent }
            if cancelling { throw CancellationError() }
            record = document.record; draft = text; baseline = text; loaded = true; stale = false; needsRecheck = false
            if mutation {
                if document.record.source == .subscription && document.record.revisionID == previousRevision {
                    notice = "订阅检查完成，原文版本未变；资源准备状态未改变。"
                } else if deferred {
                    notice = "原文已保存，请到配置资源补齐输入并完整准备。当前连接不会切换。"
                } else { notice = "原文已检查并保存，重新连接后使用新版本。" }
            }
            return true
        } catch {
            guard generation == ticket else { return false }
            if cancelling || Task.isCancelled || error is CancellationError {
                needsRecheck = true
                failure = "操作已取消，请重新读取原文核对结果；已提交的更改可能仍保留。"
            } else if let issue = error as? ConfigurationIssue {
                failure = issue.errorDescription
                if record?.source == .local, issue.scope == .submitted, issue.matches(Data(draft.utf8)) { validationIssue = issue }
            } else if let error = error as? ProfileLibraryError, [.revisionConflict, .notFound, .remoteReadOnly, .notSubscription].contains(error) {
                stale = true; failure = "源版本或来源已变化，文本仍保留。请先复制文本，再重新读取原文。"
            } else {
                failure = "操作未完成，请检查配置或资源后重试；也可重新读取原文核对结果。"
            }
            return false
        }
    }
}
