import Foundation
import Observation

@MainActor @Observable public final class NodeCollectionController {
    public private(set) var profileID: UUID?
    public private(set) var snapshot: NodeCollectionSnapshot?
    public private(set) var loading = false
    public private(set) var saving = false
    public private(set) var failure: String?
    @ObservationIgnored private var store: (any NodeCollectionStoring)?
    @ObservationIgnored private var generation: UInt64 = 0

    public init() {}
    public func attach(_ store: any NodeCollectionStoring) { self.store = store }
    public var canEdit: Bool { snapshot != nil && !loading && !saving }

    public func bind(_ profileID: UUID?) async {
        generation &+= 1
        let token = generation
        self.profileID = profileID
        snapshot = nil; failure = nil; saving = false; loading = false
        guard let profileID, let store else { return }
        loading = true
        defer { if generation == token { loading = false } }
        do {
            let loaded = try await store.nodeCollection(for: profileID)
            guard generation == token else { return }
            guard loaded.profileID == profileID else { throw NodeCollectionError.invalidContent }
            try loaded.validate()
            snapshot = loaded
        } catch { if generation == token { failure = Self.message(error) } }
    }

    public func apply(_ edit: NodeCollectionEdit) async {
        guard canEdit, let profileID, let store else { return }
        let token = generation
        saving = true; failure = nil
        defer { if generation == token { saving = false } }
        do {
            let saved = try await store.updateNodeCollection(for: profileID, edit: edit)
            guard generation == token else { return }
            guard saved.profileID == profileID else { throw NodeCollectionError.invalidContent }
            try saved.validate()
            snapshot = saved
        } catch { if generation == token { failure = Self.message(error) } }
    }

    private static func message(_ error: any Error) -> String {
        if let error = error as? ProfileLibraryError, error == .notFound { return "这份配置已删除，无法修改收藏与固定记录。" }
        if let error = error as? NodeCollectionError, case .staleOrder = error { return "列表已变化，请重新排序。" }
        return "无法保存或读取收藏与固定记录，请稍后重试。"
    }
}
