import Foundation
import Observation

@MainActor @Observable public final class SyncSettingsController {
    public private(set) var state = SyncManagementState(phase: .unavailable)
    public private(set) var isBusy = false
    public private(set) var isStopping = false
    public private(set) var isSynthetic = false
    @ObservationIgnored private var attached = false
    @ObservationIgnored private var manager: any LibrarySyncManaging = UnavailableLibrarySyncManager()
    @ObservationIgnored private var work: Task<SyncManagementState, any Error>?
    @ObservationIgnored private var generation: UInt64 = 0
    @ObservationIgnored private var changed: (@MainActor () async -> Void)?
    public init() {}
    public func attach(_ manager: any LibrarySyncManaging, synthetic: Bool = false, changed: (@MainActor () async -> Void)? = nil) {
        self.manager = manager; isSynthetic = synthetic; self.changed = changed; attached = true
    }
    public func resume() async { await perform { try await $0.resume() } }
    public func inspect() async { await perform { try await $0.inspect() } }
    public func create(enrolling: [UUID]) async { await perform { try await $0.create(enrolling: enrolling) } }
    public func join(enrolling: [UUID]) async { await perform { try await $0.join(enrolling: enrolling) } }
    public func synchronize() async { await perform { try await $0.synchronize() } }
    public func refresh() async { await perform { try await $0.refresh() } }
    public func disable(accountChanged: Bool = false) async {
        guard attached, !isStopping else { return }
        isStopping = true
        defer { isStopping = false }
        generation &+= 1
        let token = generation
        work?.cancel(); isBusy = true
        do {
            var result = try await manager.disable()
            guard token == generation else { return }
            if accountChanged { result.issue = .accountChanged }
            state = result
            await changed?()
        } catch {
            if token == generation { state = await manager.state() }
        }
        if token == generation { work = nil; isBusy = false }
    }
    private func perform(_ action: @escaping @Sendable (any LibrarySyncManaging) async throws -> SyncManagementState) async {
        guard attached, !isBusy else { return }
        let token = generation, manager = manager
        isBusy = true
        let task = Task { try await action(manager) }; work = task
        defer { if token == generation { isBusy = false; work = nil } }
        do {
            let result = try await task.value
            guard token == generation else { return }
            state = result
            await changed?()
        } catch {
            guard token == generation else { return }
            state = await manager.state()
            await changed?()
        }
    }
}
