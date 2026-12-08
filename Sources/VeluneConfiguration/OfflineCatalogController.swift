import Foundation
import Observation

public struct PreparationOutcome: Sendable {
    public let profile: PreparedProfile
    public let usingPreviousAfterFailure: Bool
    public init(profile: PreparedProfile, usingPreviousAfterFailure: Bool = false) {
        self.profile = profile; self.usingPreviousAfterFailure = usingPreviousAfterFailure
    }
}

public protocol ProfilePreparationProviding: Sendable {
    func cachedProfile(_ profileID: UUID) async throws -> PreparedProfile?
    func prepareProfile(_ profileID: UUID, force: Bool) async throws -> PreparationOutcome
}

@MainActor @Observable public final class OfflineCatalogController {
    public private(set) var profileID: UUID?
    public private(set) var prepared: PreparedProfile?
    public private(set) var loading = false
    public private(set) var preparing = false
    public private(set) var failure: String?
    @ObservationIgnored private var provider: (any ProfilePreparationProviding)?
    @ObservationIgnored private var generation: UInt64 = 0

    public init() {}
    public func attach(_ provider: any ProfilePreparationProviding) { self.provider = provider }

    public func bind(_ profileID: UUID?) async {
        generation &+= 1
        let token = generation
        self.profileID = profileID; prepared = nil; failure = nil; loading = false; preparing = false
        guard let profileID, let provider else { return }
        loading = true
        defer { if token == generation { loading = false } }
        do {
            let loaded = try await provider.cachedProfile(profileID)
            guard token == generation else { return }
            guard loaded == nil || loaded?.snapshot.profileID == profileID else { throw PreparationCacheError.invalidEntry }
            prepared = loaded
        } catch { if token == generation { failure = "准备记录无法读取，请重新准备节点目录。" } }
    }

    public func refresh() async {
        guard !preparing, !loading, let profileID, let provider else { return }
        let token = generation
        preparing = true; failure = nil
        defer { if token == generation { preparing = false } }
        do {
            let result = try await provider.prepareProfile(profileID, force: true)
            guard token == generation else { return }
            guard result.profile.snapshot.profileID == profileID else { throw PreparationCacheError.invalidEntry }
            prepared = result.profile
        } catch is CancellationError { return }
        catch { if token == generation { failure = "目录准备未完成。请检查网络与配置资源后重试；已有准备结果仍保留。" } }
    }
}
