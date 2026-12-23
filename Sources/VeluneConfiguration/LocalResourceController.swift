import Foundation
import Observation

public struct LocalResourceSelection: Sendable {
    public let binding: LocalResourceAttachmentBinding
    public let expectedRevisionID: UUID?
    public let requirement: LocalResourceRequirement
    public let maximumBytes: Int
    fileprivate let generation: UInt64
}
@MainActor @Observable public final class LocalResourceController {
    public private(set) var inventory: LocalResourceInventory?
    public private(set) var readAt: Date?
    public private(set) var failure: String?
    public private(set) var notice: String?
    public private(set) var busy = false
    public private(set) var stale = false
    @ObservationIgnored private let provider: any LocalResourceProviding
    @ObservationIgnored private let preparation: any ProfileResourceProviding
    @ObservationIgnored private let reader: @Sendable (URL, Int) async throws -> Data
    @ObservationIgnored private var profileID: UUID?
    @ObservationIgnored private var sourceRevisionID: UUID?
    @ObservationIgnored private var binding: LocalResourceAttachmentBinding?
    @ObservationIgnored private var requirements: [LocalResourceRequirement]?
    @ObservationIgnored private var generation: UInt64 = 0
    @ObservationIgnored private var operation: Task<LocalResourceInventory, any Error>?
    public init(provider: any LocalResourceProviding, preparation: any ProfileResourceProviding,
                reader: @escaping @Sendable (URL, Int) async throws -> Data = { try await LocalResourceFileReader.readCancellable($0, maximumBytes: $1) }) {
        self.provider = provider; self.preparation = preparation; self.reader = reader
    }
    public func bind(profileID: UUID, sourceRevisionID: UUID) async {
        if self.profileID != profileID || self.sourceRevisionID != sourceRevisionID {
            close(); inventory = nil; readAt = nil; binding = nil; requirements = nil; stale = false
            self.profileID = profileID; self.sourceRevisionID = sourceRevisionID
        }
        await reload()
    }
    public func close() { generation &+= 1; operation?.cancel(); busy = false }
    public func cancel() { guard busy else { return }; close(); failure = "操作已取消，请重新读取以确认附件和准备结果。"; notice = nil }
    public func pickerFailed(cancelled: Bool) {
        if cancelled { notice = "未更改附件。"; failure = nil }
        else { failure = "无法打开所选文件，请重新选择。"; notice = nil }
    }
    public func selection(for requirement: LocalResourceRequirement) -> LocalResourceSelection? {
        guard !busy, !stale, let inventory, inventory.requirements.contains(requirement) else { return nil }
        let maximum = inventory.requirements.filter { $0.relativePath == requirement.relativePath }.map(\.maximumSize).min() ?? requirement.maximumSize
        return LocalResourceSelection(binding: inventory.state.binding, expectedRevisionID: inventory.state.storedRevisionID,
                                      requirement: requirement, maximumBytes: maximum, generation: generation)
    }
    public func reload() async {
        guard !stale, let profileID, let sourceRevisionID else { return }
        let provider = provider
        _ = await run { try await provider.localResourceInventory(profileID: profileID, expectedSourceRevision: sourceRevisionID) }
    }
    @discardableResult public func selectFile(_ url: URL, selection: LocalResourceSelection) async -> Bool {
        guard !busy, !stale, selection.generation == generation, inventory?.state.binding == selection.binding else {
            failure = "文件选择期间记录已变化，请重新读取并选择文件。"; notice = nil; return false
        }
        let provider = provider, reader = reader
        return await run(success: "附件已保存；资源内容仍需准备校验，重新连接后才会使用。") {
            let content = try await reader(url, selection.maximumBytes)
            try Task.checkCancellation()
            guard !content.isEmpty, content.count <= selection.maximumBytes else { throw LocalResourceFileError.exceedsLimit }
            let resource = SnapshotResource(filename: selection.requirement.id, content: content)
            let value = try await provider.saveLocalResource(resource, binding: selection.binding, replacing: selection.expectedRevisionID)
            guard value.state.binding == selection.binding, let revision = value.state.matchingRevisionID,
                  revision != selection.expectedRevisionID,
                  let saved = value.state.files.first(where: { $0.resourceID == resource.filename }),
                  saved.byteCount == content.count, saved.digest == SnapshotReader.digest(content) else { throw ProfileResourceFailure.invalidResource }
            return value
        }
    }
    @discardableResult public func prepare() async -> Bool {
        guard !busy, !stale, let inventory, !inventory.requirements.isEmpty, inventory.missing.isEmpty else { return false }
        let provider = provider, preparation = preparation, binding = inventory.state.binding
        return await run(success: "资源已准备，重新连接后才会使用新结果。") {
            _ = try await preparation.refreshResources(profileID: binding.profileID, expectedSourceRevision: binding.sourceRevisionID)
            let value = try await provider.localResourceInventory(profileID: binding.profileID, expectedSourceRevision: binding.sourceRevisionID)
            guard value.state.matchingRevisionID == inventory.state.matchingRevisionID, value.preparedRevisionID != nil else { throw ProfileResourceFailure.attachmentChanged }
            return value
        }
    }
    @discardableResult public func remove() async -> Bool {
        guard !busy, !stale, let inventory, let revision = inventory.state.matchingRevisionID else { return false }
        let provider = provider
        return await run(success: "本机附件已移除，重新连接前需要重新选择并准备资源。") {
            let value = try await provider.removeLocalResources(binding: inventory.state.binding, expectedRevisionID: revision)
            guard value.state.matchingRevisionID == nil, value.state.files.isEmpty, value.preparedRevisionID == nil else { throw ProfileResourceFailure.invalidResource }
            return value
        }
    }
    private func run(success: String? = nil, _ work: @escaping @Sendable () async throws -> LocalResourceInventory) async -> Bool {
        generation &+= 1; let ticket = generation
        let previous = operation; previous?.cancel()
        busy = true; failure = nil; notice = nil
        defer { if generation == ticket { busy = false; operation = nil } }
        if let previous { _ = await previous.result }
        guard generation == ticket, !Task.isCancelled else { return false }
        let task = Task { try await work() }; operation = task
        do {
            let value = try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
            try Task.checkCancellation()
            guard generation == ticket else { return false }
            try value.validate()
            guard value.state.binding.profileID == profileID, value.state.binding.sourceRevisionID == sourceRevisionID,
                  binding == nil || binding == value.state.binding else { throw ProfileResourceFailure.sourceChanged }
            guard requirements == nil || requirements == value.requirements else { throw ProfileResourceFailure.invalidResource }
            inventory = value; binding = value.state.binding; requirements = value.requirements; readAt = Date(); notice = success
            return true
        } catch {
            guard generation == ticket else { return false }
            let reason = error as? ProfileResourceFailure
            if reason == .sourceChanged || reason == .notFound || reason == .attachmentChanged {
                inventory = nil; readAt = nil
                stale = reason != .attachmentChanged
            }
            if let reason { failure = reason.message }
            else if error is CancellationError { failure = "操作已取消，请重新读取以确认附件和准备结果。" }
            else if let file = error as? LocalResourceFileError {
                failure = file == .exceedsLimit ? "所选文件超过此资源的容量限制，请选择较小文件。" : "所选内容不是可读取的常规文件，请重新选择。"
            } else { failure = "无法确认本地附件记录，请重新读取或稍后重试。" }
            return false
        }
    }
}
