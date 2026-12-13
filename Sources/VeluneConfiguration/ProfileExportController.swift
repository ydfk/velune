import Foundation
import Observation

public enum ProfileExportFailure: Error, Sendable {
    case sourceChanged, notFound, cancelled, unreadable, unavailable
    public var message: String {
        switch self {
        case .sourceChanged: "配置版本或来源已变化，请返回后重新打开导出页面。"
        case .notFound: "这份配置已被删除。"
        case .cancelled: "读取已取消，可以重新读取原文。"
        case .unreadable: "原文未通过完整性检查，无法导出。请返回核对配置。"
        case .unavailable: "暂时无法读取原文，请重试。"
        }
    }
}
@MainActor @Observable public final class ProfileExportController {
    public private(set) var record: ProfileRecord?
    public private(set) var snapshot: ProfileYAMLExport?
    public private(set) var readAt: Date?
    public private(set) var loading = false
    public private(set) var failure: ProfileExportFailure?
    @ObservationIgnored private let provider: any ProfileYAMLExportProviding
    @ObservationIgnored private var generation: UInt64 = 0
    @ObservationIgnored private var operation: Task<ProfileYAMLExport, any Error>?

    public init(provider: any ProfileYAMLExportProviding) { self.provider = provider }

    public func bind(_ record: ProfileRecord?) async {
        close(); self.record = record
        if record == nil { failure = .notFound }
        else { await reload() }
    }

    public func close() {
        generation &+= 1; operation?.cancel(); operation = nil
        snapshot = nil; readAt = nil; failure = nil; loading = false
    }

    public func reload() async {
        guard let record, !loading else { return }
        generation &+= 1; let ticket = generation, provider = provider
        snapshot = nil; readAt = nil; failure = nil; loading = true
        let task = Task {
            try await provider.yamlExport(profileID: record.id, expectedRevisionID: record.revisionID, expectedSource: record.source)
        }
        operation = task
        defer { if generation == ticket { operation = nil; loading = false } }
        do {
            let value = try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
            try Task.checkCancellation()
            guard generation == ticket else { return }
            guard value.profileID == record.id, value.revisionID == record.revisionID, value.source == record.source else {
                throw ProfileLibraryError.revisionConflict
            }
            snapshot = value; readAt = Date()
        } catch {
            guard generation == ticket else { return }
            if error is CancellationError { failure = .cancelled }
            else if let error = error as? ProfileLibraryError {
                switch error {
                case .revisionConflict: failure = .sourceChanged
                case .notFound: failure = .notFound
                case .invalidContent, .corruptStore: failure = .unreadable
                default: failure = .unavailable
                }
            } else { failure = .unavailable }
        }
    }
}
