import Foundation
import Observation

@MainActor @Observable public final class NodeCollectionController {
    public private(set) var profileID: UUID?
    public private(set) var snapshot: NodeCollectionSnapshot?
    public private(set) var loading = false
    public private(set) var saving = false
    public private(set) var refreshing = false
    @ObservationIgnored private var refreshRequested = false
    public private(set) var failure: String?
    @ObservationIgnored private var store: (any NodeCollectionStoring)?
    @ObservationIgnored private var generation: UInt64 = 0

    public init() {}
    public func attach(_ store: any NodeCollectionStoring) { self.store = store }
    public var canEdit: Bool { snapshot != nil && !loading && !saving && !refreshing }

    public func bind(_ profileID: UUID?) async {
        generation &+= 1
        let token = generation
        self.profileID = profileID
        snapshot = nil; failure = nil; saving = false; loading = false; refreshing = false; refreshRequested = false
        guard let profileID, let store else { return }
        loading = true
        do {
            let loaded = try await store.nodeCollection(for: profileID)
            guard generation == token else { return }
            guard loaded.profileID == profileID else { throw NodeCollectionError.invalidContent }
            try loaded.validate()
            snapshot = loaded
        } catch { if generation == token { failure = Self.message(error) } }
        guard generation == token else { return }
        loading = false
        if refreshRequested { await refresh() }
    }

    // 后台重读保留当前列表；保存或初次读取期间的刷新合并到操作完成之后。
    public func refresh() async {
        guard let id = profileID, let store else { return }
        if loading || saving || refreshing { refreshRequested = true; return }
        let token = generation
        repeat {
            refreshRequested = false; refreshing = true
            do {
                let latest = try await store.nodeCollection(for: id)
                guard generation == token else { return }
                guard latest.profileID == id else { throw NodeCollectionError.invalidContent }
                try latest.validate()
                snapshot = latest; failure = nil
            } catch {
                guard generation == token else { return }
                if let error = error as? ProfileLibraryError, error == .notFound { snapshot = nil }
                failure = Self.message(error)
            }
            refreshing = false
        } while refreshRequested && generation == token
    }

    public func apply(_ edit: NodeCollectionEdit) async {
        guard canEdit, let profileID, let store else { return }
        let token = generation
        saving = true; failure = nil
        do {
            let saved = try await store.updateNodeCollection(for: profileID, edit: edit)
            guard generation == token else { return }
            guard saved.profileID == profileID else { throw NodeCollectionError.invalidContent }
            try saved.validate()
            snapshot = saved
        } catch { if generation == token { failure = Self.message(error) } }
        guard generation == token else { return }
        saving = false
        if refreshRequested { await refresh() }
    }

    private static func message(_ error: any Error) -> String {
        if let error = error as? ProfileLibraryError, error == .notFound { return "这份配置已删除，无法修改收藏与固定记录。" }
        if let error = error as? NodeCollectionError, case .staleOrder = error { return "列表已变化，请重新排序。" }
        return "无法保存或读取收藏与固定记录，请稍后重试。"
    }
}
