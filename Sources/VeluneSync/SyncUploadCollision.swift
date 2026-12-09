import Foundation

public struct SyncUploadCollisionInput: Sendable {
    public let local: EncryptedSyncRecord
    public let remote: [EncryptedSyncRecord]
}

extension SyncOutboxStore {
    public func uploadCollisions() throws -> [SyncUploadCollisionInput] {
        let blocked = Set(try blockedVersions().map(\.storageKey)), candidates = try candidates()
        return try pendingRecords().filter { blocked.contains($0.version.storageKey) }.map { local in
            let remote = candidates.map(\.received.encrypted).filter { $0.version == local.version && $0 != local }
                .sorted { SyncRecordCipher.fingerprint(of: $0) < SyncRecordCipher.fingerprint(of: $1) }
            return SyncUploadCollisionInput(local: local, remote: remote)
        }
    }

    // 仅在资料库已持久保存恢复副本与退休导出后调用；不删除云端记录或候选。
    public func retireUpload(_ expected: EncryptedSyncRecord) throws {
        guard expected.isValid, expected.spaceID == scope.spaceID else { throw SyncStoreError.invalidRecord }
        let version = expected.version, fingerprint = SyncRecordCipher.fingerprint(of: expected)
        let pending = try rows().filter { $0.profileID == version.profileID && $0.revisionID == version.revisionID }
        for row in pending { guard try decode(row) == expected else { throw SyncStoreError.invalidRecord } }
        let receipts = try receiptRows().filter { $0.versionKey == version.storageKey }
        guard receipts.allSatisfy({ $0.fingerprint == fingerprint }) else { throw SyncStoreError.invalidRecord }
        let blocked = try blockedRows().filter { $0.versionKey == version.storageKey }
        for row in pending { context.delete(row) }
        for row in receipts { context.delete(row) }
        for row in blocked { context.delete(row) }
        try save()
    }
}
