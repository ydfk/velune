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

    public init(core: any RuntimeCoreControlling, store: DeviceRoutingStore, profileID: UUID,
                preparation: RoutingPreparationIdentity? = nil) {
        self.core = core; self.store = store; self.profileID = profileID
        restoration = RoutingStartupRestorer.restore(core: core, store: store, profileID: profileID, preparation: preparation)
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
                try store.transaction(profileID: profileID) { state in
                    if let selection = reply.selection {
                        state.preferences.choices[selection.name] = selection.selected
                        state.pending?.selections.removeValue(forKey: selection.name)
                    }
                    if let mode = reply.mode { state.preferences.mode = mode; state.pending?.mode = nil }
                    if var pending = state.pending {
                        pending.id = UUID()
                        state.pending = pending.isEmpty ? nil : pending
                    }
                }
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

}
