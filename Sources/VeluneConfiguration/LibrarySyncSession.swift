import Foundation
#if SWIFT_PACKAGE
import VeluneSync
#endif

// 会话拥有所有启动/协调任务。停止等待任务退出后，管理器才可清除资料归属开关。
actor LibrarySyncSession {
    let store: SyncOutboxStore
    private let inbound: LibraryInboundCoordinator
    private let outbound: LibrarySyncCoordinator
    private let transport: any LibrarySyncTransport
    private var task: Task<SyncManagementState, any Error>?
    private var stopped = false
    init(library: ProfileLibrary, root: URL, opened: OpenedSyncSpace, factory: LibrarySyncTransportFactory) throws {
        store = try SyncOutboxStore(root: root, scope: opened.descriptor.scope)
        inbound = try LibraryInboundCoordinator(library: library, store: store, opened: opened)
        outbound = try LibrarySyncCoordinator(library: library, store: store, opened: opened)
        transport = factory(store, inbound)
    }
    func run(start: Bool = false, network: Bool = false) async throws -> SyncManagementState {
        guard !stopped else { throw CancellationError() }
        guard task == nil else { throw SyncManagementIssue.busy }
        let transport = transport, inbound = inbound, outbound = outbound, store = store
        let work = Task {
            if start { try await transport.start() }
            try Task.checkCancellation()
            var progress = try await outbound.runOnce()
            try await transport.refreshPending()
            if network {
                // 连续编辑可能产生下一份冻结版本；每次手动检查限制往返次数，不无限占用前台。
                for _ in 0..<3 {
                    try await transport.synchronizeNow()
                    try Task.checkCancellation()
                    progress = try await outbound.runOnce()
                    _ = try await inbound.validatePendingCandidates()
                    _ = try await inbound.applyPending()
                    try await transport.refreshPending()
                    let state = await transport.status()
                    if progress.outboundRecords == 0 || state.issue != nil || state.phase == .failed || state.phase == .stopped { break }
                }
            } else {
                _ = try await inbound.validatePendingCandidates()
                _ = try await inbound.applyPending()
            }
            try Task.checkCancellation()
            progress = try await outbound.runOnce()
            let driver = await transport.status()
            var result = SyncManagementState(phase: .enabled)
            result.queued = progress.outboundRecords; result.localPending = progress.pendingLocalProfiles
            result.remotePending = try await store.pendingValidatedFrontiers().count
            result.unmatchedReceipts = progress.unmatchedReceipts
            result.blocked = try await store.blockedVersions().count
            result.issue = driver.issue.map(Self.issue)
            if result.issue == nil && progress.deferredByBudget { result.issue = .queueFull }
            if driver.phase == .failed || driver.phase == .stopped { result.issue = result.issue ?? .network }
            if network && result.issue == nil { result.lastCheckedAt = Date() }
            return result
        }
        task = work
        defer { task = nil }
        return try await work.value
    }
    func stop() async {
        guard !stopped else { return }
        stopped = true
        let work = task
        work?.cancel()
        await outbound.invalidate()
        await transport.stop()
        _ = await work?.result
    }
    static func issue(_ issue: CloudSyncIssue) -> SyncManagementIssue {
        switch issue {
        case .accountUnavailable: .accountUnavailable
        case .accountChanged: .accountChanged
        case .storage: .storage
        case .invalidRemote: .invalidData
        case .conflict: .conflict
        case .quotaExceeded: .quota
        case .zoneRemoved: .spaceMissing
        default: .network
        }
    }
}
