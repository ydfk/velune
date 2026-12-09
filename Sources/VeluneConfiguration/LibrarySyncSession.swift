import Foundation
#if SWIFT_PACKAGE
import VeluneSync
#endif

// 会话拥有所有启动/协调任务。停止等待任务退出后，管理器才可清除资料归属开关。
actor LibrarySyncSession {
    let store: SyncOutboxStore
    private let library: ProfileLibrary
    private let opened: OpenedSyncSpace
    private let inbound: LibraryInboundCoordinator
    private let outbound: LibrarySyncCoordinator
    private let transport: any LibrarySyncTransport
    private var task: Task<SyncManagementState, any Error>?
    private var stopped = false
    init(library: ProfileLibrary, root: URL, opened: OpenedSyncSpace, factory: LibrarySyncTransportFactory) throws {
        self.library = library; self.opened = opened
        store = try SyncOutboxStore(root: root, scope: opened.descriptor.scope)
        inbound = try LibraryInboundCoordinator(library: library, store: store, opened: opened)
        outbound = try LibrarySyncCoordinator(library: library, store: store, opened: opened)
        transport = factory(store, inbound)
    }
    func run(start: Bool = false, network: Bool = false, recovering: UploadCollisionToken? = nil) async throws -> SyncManagementState {
        guard !stopped else { throw CancellationError() }
        guard task == nil else { throw SyncManagementIssue.busy }
        let transport = transport, inbound = inbound, outbound = outbound, store = store, library = library, opened = opened
        let work = Task {
            do {
                if let recovering {
                    await transport.stop()
                    try Task.checkCancellation()
                    var recoveryCommitted = false
                    do {
                        guard let input = try await store.uploadCollisions().first(where: { $0.local.version.profileID == recovering.profileID }) else { throw ProfileLibraryError.revisionConflict }
                        try await library.recoverUploadCollision(recovering, input: input, opened: opened)
                        recoveryCommitted = true
                        try Task.checkCancellation()
                        _ = try await outbound.runOnce()
                    } catch {
                        try Task.checkCancellation()
                        if !recoveryCommitted { try await transport.start() }
                        throw error
                    }
                    try Task.checkCancellation()
                    try await transport.start()
                }
                if start {
                    // 恢复后的旧导出必须先清理，不能让自动调度抢先重发已经退休的密文。
                    _ = try await outbound.runOnce()
                    try Task.checkCancellation()
                    try await transport.start()
                }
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
                result.collisions = try await library.uploadCollisionSummaries(store.uploadCollisions(), opened: opened)
                result.issue = driver.issue.map(Self.issue)
                if result.issue == nil && result.blocked > 0 { result.issue = .conflict }
                if result.issue == nil && progress.deferredByBudget { result.issue = .queueFull }
                if driver.phase == .failed || driver.phase == .stopped { result.issue = result.issue ?? .network }
                if network && result.issue == nil { result.lastCheckedAt = Date() }
                return result
            } catch {
                // 取消可能与异步 start 交错；等待迟到的启动后再次停止，不能留下无人拥有的引擎。
                if Task.isCancelled { await transport.stop() }
                throw error
            }
        }
        task = work
        defer { task = nil }
        return try await work.value
    }
    func previewUploadCollision(_ profileID: UUID) async throws -> UploadCollisionPreview {
        guard !stopped, task == nil else { throw SyncManagementIssue.busy }
        guard let input = try await store.uploadCollisions().first(where: { $0.local.version.profileID == profileID }) else { throw ProfileLibraryError.revisionConflict }
        return try await library.uploadCollisionPreview(input, opened: opened)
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
