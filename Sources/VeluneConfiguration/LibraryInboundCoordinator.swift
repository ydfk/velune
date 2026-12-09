import Foundation
#if SWIFT_PACKAGE
import VeluneSync
#endif

public struct LibraryInboundReport: Sendable {
    public let appliedProfiles: Int
    public let conflictCopies: Int
    public let deferredProfiles: Int
}

// 一次空间会话一个实例；接收与应用共用顺序门，避免校验期间裁剪正在应用的候选。
public actor LibraryInboundCoordinator: SyncCandidateIngesting {
    private let library: ProfileLibrary
    private let store: SyncOutboxStore
    private let opened: OpenedSyncSpace
    private var locked = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    public init(library: ProfileLibrary, store: SyncOutboxStore, opened: OpenedSyncSpace) throws {
        guard store.scope == opened.descriptor.scope else { throw SyncStoreError.wrongSpace }
        self.library = library; self.store = store; self.opened = opened
    }
    public func ingest(_ received: ReceivedSyncRecord, blocking: SyncRecordVersion? = nil) async throws {
        await acquire(); defer { release() }
        try Task.checkCancellation()
        try await validateAndStage(received, blocking: blocking)
    }
    public func validatePendingCandidates() async throws -> Int {
        await acquire(); defer { release() }
        try Task.checkCancellation()
        var count = 0
        for candidate in try await store.candidates() where candidate.validationState == nil {
            try await validateAndStage(candidate.received, blocking: nil)
            count += 1
        }
        return count
    }
    private func validateAndStage(_ received: ReceivedSyncRecord, blocking: SyncRecordVersion?) async throws {
        do {
            try await store.stageValidatedCandidate(received, keyID: opened.descriptor.keyID, key: opened.key, blocking: blocking) { [library, opened] body in
                try await library.validateRemoteSyncBody(body, profileID: received.encrypted.version.profileID, opened: opened)
            }
        } catch {
            // 有空间时保留失败密文供诊断；错误仍上抛，事件门不得推进检查点。
            try? await store.stageCandidate(received, blocking: blocking)
            throw error
        }
    }
    public func applyPending() async throws -> LibraryInboundReport {
        await acquire(); defer { release() }
        try Task.checkCancellation()
        var applied = 0, copies = 0, deferred = 0
        for frontier in try await store.pendingValidatedFrontiers() {
            let result = try await library.applyRemoteSyncFrontier(frontier.map { $0.received.encrypted }, opened: opened)
            switch result {
            case .deferredLocalChanges: deferred += 1
            case .applied(let count):
                try await store.markCandidatesApplied(frontier)
                applied += 1; copies += count
            }
        }
        return LibraryInboundReport(appliedProfiles: applied, conflictCopies: copies, deferredProfiles: deferred)
    }
    private func acquire() async {
        if !locked { locked = true; return }
        await withCheckedContinuation { waiters.append($0) }
    }
    private func release() {
        if waiters.isEmpty { locked = false }
        else { waiters.removeFirst().resume() }
    }
}
