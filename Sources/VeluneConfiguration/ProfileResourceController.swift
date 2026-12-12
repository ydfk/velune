import Foundation
import Observation

public enum ProfileResourceFailure: String, Error, Sendable {
    case sourceChanged, preparationChanged, attachmentChanged, notFound, missingAttachment, unsupported, limitExceeded, invalidResource, downloadFailed, busy, cancelled, unavailable
    public var message: String {
        switch self {
        case .attachmentChanged: "本地附件已变化，请重新读取后再操作。"
        case .sourceChanged: "配置在操作期间已变化，请重新打开资源页面。"
        case .preparationChanged: "准备结果已更新或不再可用，请返回重新读取资源记录。"
        case .notFound: "这份配置已被删除。"
        case .missingAttachment: "配置引用了本地文件，需要先补齐资源附件。"
        case .unsupported: "此资源格式或下载路由暂不支持。"
        case .limitExceeded: "资源或准备缓存超过容量限制，请减少资源后重试。"
        case .invalidResource: "资源未通过校验，请检查内容后重试。"
        case .downloadFailed: "资源下载未完成，请检查网络或稍后重试。"
        case .busy: "已有准备任务正在处理，请稍后重试。"
        case .cancelled: "本次准备已取消或被其他任务取代，请重新读取结果。"
        case .unavailable: "无法确认准备结果，请重新读取或稍后重试。"
        }
    }
}
@MainActor @Observable public final class ProfileResourceController {
    public private(set) var profileID: UUID?
    public private(set) var sourceRevisionID: UUID?
    public private(set) var inventory: ProfileResourceInventory?
    public private(set) var readAt: Date?
    public private(set) var loading = false
    public private(set) var updating = false
    public private(set) var failure: ProfileResourceFailure?
    public private(set) var updated = false
    @ObservationIgnored private let provider: any ProfileResourceProviding
    @ObservationIgnored private var generation: UInt64 = 0
    @ObservationIgnored private var operation: Task<ProfileResourceInventory, any Error>?
    public init(provider: any ProfileResourceProviding) { self.provider = provider }
    public func bind(profileID: UUID, sourceRevisionID: UUID) async {
        close(); self.profileID = profileID; self.sourceRevisionID = sourceRevisionID
        inventory = nil; readAt = nil; failure = nil; updated = false
        await reload()
    }
    public func close() {
        generation &+= 1; operation?.cancel(); operation = nil; loading = false; updating = false
    }
    public func cancelUpdate() {
        guard updating else { return }; close(); failure = .cancelled; updated = false
    }
    public func reload() async { guard !updating else { return }; await run(update: false) }
    public func refreshResources() async { guard !loading, !updating else { return }; await run(update: true) }
    private func run(update: Bool) async {
        guard let profileID, let sourceRevisionID else { return }
        generation &+= 1; let token = generation
        operation?.cancel(); failure = nil; updated = false; loading = !update; updating = update
        let provider = provider
        let task = Task {
            if update { return try await provider.refreshResources(profileID: profileID, expectedSourceRevision: sourceRevisionID) }
            return try await provider.resourceInventory(profileID: profileID, expectedSourceRevision: sourceRevisionID)
        }
        operation = task
        defer { if generation == token { loading = false; updating = false; operation = nil } }
        do {
            let value = try await task.value
            guard generation == token else { return }
            try value.validate()
            guard value.profileID == profileID, value.sourceRevisionID == sourceRevisionID else { throw ProfileResourceFailure.sourceChanged }
            inventory = value; readAt = Date(); updated = update
        } catch {
            if generation == token { failure = error as? ProfileResourceFailure ?? (error is CancellationError ? .cancelled : .unavailable) }
        }
    }
}
