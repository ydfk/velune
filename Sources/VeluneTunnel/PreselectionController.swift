import Foundation
import Observation

public protocol RoutingIntentProviding: Sendable {
    func pending(_ profileID: UUID) async throws -> PendingRoutingIntent?
    func queue(_ profileID: UUID, preparation: RoutingPreparationIdentity, group: String, node: String) async throws -> PendingRoutingIntent
    func clear(_ profileID: UUID, expectedID: UUID) async throws
}

public protocol RoutingModeProviding: RoutingIntentProviding {
    func preferences(_ profileID: UUID) async throws -> DeviceRoutingPreferences?
    func queueMode(_ profileID: UUID, preparation: RoutingPreparationIdentity, mode: ProxyMode) async throws -> PendingRoutingIntent
}

@MainActor @Observable public final class PreselectionController {
    public private(set) var profileID: UUID?
    public private(set) var preparation: RoutingPreparationIdentity?
    public private(set) var preferences: DeviceRoutingPreferences?
    public private(set) var pending: PendingRoutingIntent?
    public private(set) var loading = false
    public private(set) var saving = false
    public private(set) var enabled = false
    public private(set) var failure: String?
    @ObservationIgnored private var provider: (any RoutingIntentProviding)?
    @ObservationIgnored private var generation: UInt64 = 0

    public init() {}
    public func attach(_ provider: any RoutingIntentProviding) { self.provider = provider }
    public func setEnabled(_ enabled: Bool) { self.enabled = enabled }
    public var stale: Bool { pending != nil && pending?.preparation != preparation }
    public var canQueue: Bool { enabled && profileID != nil && preparation != nil && provider != nil && !loading && !saving && !stale }
    public var canClear: Bool { enabled && profileID != nil && provider != nil && pending != nil && !loading && !saving }

    public func bind(profileID: UUID?, preparation: RoutingPreparationIdentity?) async {
        generation &+= 1
        let token = generation
        self.profileID = profileID; self.preparation = preparation
        preferences = nil
        pending = nil; failure = nil; loading = false; saving = false
        guard let profileID, let provider else { return }
        loading = true
        defer { if generation == token { loading = false } }
        do {
            let loaded = try await provider.pending(profileID)
            guard generation == token else { return }
            pending = loaded
            if let modes = provider as? any RoutingModeProviding {
                let saved = try await modes.preferences(profileID)
                guard generation == token else { return }
                preferences = saved
            }
        } catch { if generation == token { failure = "无法读取离线预选，请检查本机共享容器后重试。" } }
    }

    public func queue(group: String, node: String) async {
        await save { provider, profileID, preparation in
            try await provider.queue(profileID, preparation: preparation, group: group, node: node)
        }
    }

    public func queueMode(_ mode: ProxyMode) async {
        await save { provider, profileID, preparation in
            guard let modes = provider as? any RoutingModeProviding else { throw DeviceRoutingStoreError.coordinationUnavailable }
            return try await modes.queueMode(profileID, preparation: preparation, mode: mode)
        }
    }

    private func save(_ action: @MainActor (any RoutingIntentProviding, UUID, RoutingPreparationIdentity) async throws -> PendingRoutingIntent) async {
        guard canQueue, let profileID, let preparation, let provider else { return }
        let token = generation
        saving = true; failure = nil
        defer { if token == generation { saving = false } }
        do {
            let saved = try await action(provider, profileID, preparation)
            guard token == generation else { return }
            guard saved.preparation == preparation else { throw DeviceRoutingStoreError.staleIntent }
            pending = saved
        } catch is CancellationError { return }
        catch { if token == generation { failure = "预选未能保存。配置或记录可能已变化，请刷新后重试。" } }
    }

    public func clear() async {
        guard canClear, let profileID, let pending, let provider else { return }
        let token = generation
        saving = true; failure = nil
        defer { if token == generation { saving = false } }
        do {
            try await provider.clear(profileID, expectedID: pending.id)
            guard token == generation else { return }
            self.pending = nil
        } catch { if token == generation { failure = "预选已变化或未能清除，请刷新后重试。" } }
    }
}
