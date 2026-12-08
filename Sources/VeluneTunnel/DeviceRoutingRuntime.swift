import Foundation

public protocol RuntimeCoreControlling: Sendable {
    func control(_ request: CoreControlRequest) throws -> CoreControlReply
    func stop()
}

// 修改、保存和停止串行执行；网络测速不持有此锁，避免阻塞停止取消。
public final class DeviceRoutingRuntime: @unchecked Sendable {
    private let core: any RuntimeCoreControlling
    private let store: DeviceRoutingStore
    private let profileID: UUID
    private let lock = NSLock()
    private var stopped = false
    public let restoration: RoutingRestoration?

    public init(core: any RuntimeCoreControlling, store: DeviceRoutingStore, profileID: UUID) {
        self.core = core; self.store = store; self.profileID = profileID
        restoration = Self.restore(core: core, store: store, profileID: profileID)
    }

    public func control(_ request: CoreControlRequest) throws -> CoreControlReply {
        guard request.isValid else { throw CoreControlFailure.invalidRequest }
        if request.command != .select && request.command != .setMode {
            guard lock.withLock({ !stopped }) else { throw CoreControlFailure.notRunning }
            return try core.control(request)
        }
        return try lock.withLock {
            guard !stopped else { throw CoreControlFailure.notRunning }
            let reply = try core.control(request)
            try reply.validate(for: request)
            let persistence: RoutingPersistence
            do {
                var preferences = try store.read(profileID: profileID) ?? DeviceRoutingPreferences()
                if let selection = reply.selection { preferences.choices[selection.name] = selection.selected }
                if let mode = reply.mode { preferences.mode = mode }
                try store.save(preferences, profileID: profileID)
                persistence = .saved
            } catch { persistence = .unavailable }
            return CoreControlReply(mode: reply.mode, selection: reply.selection, persistence: persistence)
        }
    }

    public func stop() {
        lock.withLock {
            guard !stopped else { return }
            stopped = true
            core.stop()
        }
    }

    private static func restore(core: any RuntimeCoreControlling, store: DeviceRoutingStore,
                                profileID: UUID) -> RoutingRestoration? {
        let preferences: DeviceRoutingPreferences
        do {
            guard let existing = try store.read(profileID: profileID) else { return nil }
            preferences = existing
        } catch { return RoutingRestoration(storageUnavailable: true) }
        var modeUnavailable = false, restored = 0, unavailable = 0
        if let mode = preferences.mode {
            do {
                let request = CoreControlRequest(.setMode, mode: mode)
                try core.control(request).validate(for: request)
            } catch { modeUnavailable = true }
        }
        for (group, node) in preferences.choices.sorted(by: { $0.key < $1.key }) {
            do {
                let request = CoreControlRequest(.select, group: group, node: node)
                try core.control(request).validate(for: request)
                restored += 1
            } catch { unavailable += 1 }
        }
        // 不丢弃暂时失效的旧选择；订阅恢复后可再次尝试，由用户的新选择替换。
        return RoutingRestoration(restoredChoices: restored, unavailableChoices: unavailable, modeUnavailable: modeUnavailable)
    }
}
