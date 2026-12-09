import Foundation
#if SWIFT_PACKAGE
import VeluneSync
#endif

public struct LibrarySyncProgress: Sendable {
    public let outboundRecords: Int
    public let pendingLocalProfiles: Int
    public let unmatchedReceipts: Int
    public let deferredByBudget: Bool
}

// 只协调本机日志与加密队列；网络由独立 CKSyncEngine 驱动，远端候选不在此处覆盖资料。
public actor LibrarySyncCoordinator {
    private let library: ProfileLibrary
    private let store: SyncOutboxStore
    private let opened: OpenedSyncSpace
    private var generation: UInt64 = 0
    private var operation: UUID?

    public init(library: ProfileLibrary, store: SyncOutboxStore, opened: OpenedSyncSpace) throws {
        try opened.descriptor.verify(key: opened.key, account: opened.account)
        guard store.scope == opened.descriptor.scope else { throw SyncStoreError.wrongSpace }
        self.library = library; self.store = store; self.opened = opened
    }
    public func invalidate() { generation &+= 1 }

    public func runOnce() async throws -> LibrarySyncProgress {
        guard operation == nil else { throw LibrarySyncError.busy }
        let id = UUID(), token = generation
        operation = id
        defer { if operation == id { operation = nil } }
        _ = try await library.requireActiveSyncScope(opened)
        try check(token)
        // 本机已确认、跨库清理尚未结束的版本优先完成清理，不再上传。
        let reservations = try await library.preparedSyncExports(opened)
        for reservation in reservations where reservation.retired {
            try check(token)
            try await store.retireUpload(reservation.encrypted)
            try check(token)
            try await library.releaseRetiredSyncExport(reservation, opened: opened)
        }
        for reservation in reservations where reservation.confirmed { try await finishConfirmed(reservation, token: token) }
        _ = try await processReceipts(token: token)
        try check(token)
        _ = try await store.recoverIdenticalBlockedUploads()
        let unmatched = try await processReceipts(token: token)
        let profiles = try await library.syncWorkProfileIDs(opened)
        var deferredByBudget = false
        for profileID in profiles {
            try check(token)
            do {
                guard let prepared = try await library.prepareSyncExport(for: profileID, opened: opened), !prepared.confirmed else { continue }
                try check(token)
                try await store.enqueue(prepared.encrypted)
            } catch LibrarySyncError.queueFull {
                deferredByBudget = true; break
            } catch SyncStoreError.budgetExceeded {
                deferredByBudget = true; break
            }
        }
        try check(token)
        let queued = try await store.pendingRecords().count
        let remaining = try await library.syncWorkProfileIDs(opened).count
        try check(token)
        return LibrarySyncProgress(outboundRecords: queued, pendingLocalProfiles: remaining, unmatchedReceipts: unmatched, deferredByBudget: deferredByBudget)
    }

    private func processReceipts(token: UInt64) async throws -> Int {
        var unmatched = 0
        let receipts = try await store.uploadReceipts()
        for receipt in receipts {
            try check(token)
            if try await library.confirmSyncUpload(receipt, opened: opened) {
                try check(token)
                try await store.consumeUploadReceipt(receipt)
                _ = try await store.acknowledge([receipt.version])
                try check(token)
                _ = try await library.releaseConfirmedSyncExport(receipt.version, fingerprint: receipt.fingerprint, opened: opened)
            } else { unmatched += 1 }
        }
        return unmatched
    }

    private func finishConfirmed(_ reservation: PreparedLibrarySyncExport, token: UInt64) async throws {
        try check(token)
        let version = reservation.encrypted.version
        if let receipt = try await store.uploadReceipts().first(where: { $0.version == version }) {
            guard receipt.fingerprint == reservation.fingerprint else { throw LibrarySyncError.conflictingReceipt }
            try check(token)
            try await store.consumeUploadReceipt(receipt)
        }
        try check(token)
        _ = try await store.acknowledge([version])
        try check(token)
        _ = try await library.releaseConfirmedSyncExport(version, fingerprint: reservation.fingerprint, opened: opened)
    }
    private func check(_ token: UInt64) throws {
        try Task.checkCancellation()
        guard token == generation else { throw CancellationError() }
    }
}
