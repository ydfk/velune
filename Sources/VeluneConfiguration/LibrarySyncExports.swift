import Foundation
import SwiftData
#if SWIFT_PACKAGE
import VeluneSync
#endif

extension ProfileLibrary {
    public func preparedSyncExports(_ opened: OpenedSyncSpace) throws -> [PreparedLibrarySyncExport] {
        let binding = try requireActiveSyncScope(opened)
        return try syncExportRows().filter { $0.accountStorageID == binding.accountStorageID && $0.spaceID == binding.spaceID }
            .map { try decodeSyncExport($0, opened: opened) }
    }

    // 每份资料仅保留一个待确认版本；新编辑留在变更日志，确认后再基于已上传父版本冻结。
    public func prepareSyncExport(for profileID: UUID, opened: OpenedSyncSpace) throws -> PreparedLibrarySyncExport? {
        let binding = try requireActiveSyncScope(opened)
        guard let member = try syncMembershipEntity(profileID), member.binding == binding else { throw LibrarySyncError.belongsToAnotherScope }
        let rows = try syncExportRows()
        if let reserved = rows.first(where: { $0.profileID == profileID }) {
            guard reserved.uploadState != "retired" else { throw LibrarySyncError.busy }
            return try decodeSyncExport(reserved, opened: opened)
        }
        guard let token = try syncChange(profileID)?.token else { return nil }
        let exported = try exportSyncChange(token)
        let encoder = JSONEncoder(); encoder.outputFormatting = .sortedKeys
        let body = try exported.document.map { try encoder.encode($0) }
        guard member.acknowledgedRevisionID == nil || member.acknowledgedClock != nil else { throw LibrarySyncError.legacyCausalContext }
        let baseClock = try (member.observedClock ?? member.acknowledgedClock).map(SyncCausalClock.decode) ?? SyncCausalClock()
        let clock = try baseClock.incrementing(replicaID: syncReplicaID(binding))
        let record = try SyncRecordCipher.seal(document: body,
            version: SyncRecordVersion(profileID: profileID, revisionID: token.changeID), parentRevisionID: member.acknowledgedRevisionID,
            spaceID: binding.spaceID, keyID: opened.descriptor.keyID, key: opened.key, clock: clock)
        let payload = try encoder.encode(record)
        guard rows.count < SyncOutboxStore.maximumRecords,
              rows.reduce(0, { $0 + $1.payload.count }) + payload.count <= SyncOutboxStore.maximumPayloadBytes else { throw LibrarySyncError.queueFull }
        context.insert(StoredLibrarySyncExport(record: record, binding: binding, payload: payload))
        try save()
        return PreparedLibrarySyncExport(encrypted: record, confirmed: false)
    }

    // 本机确认与变更标记条件清除一起提交；保留确认后的租约，跨数据库清理中断仍可恢复。
    public func confirmSyncUpload(_ receipt: SyncUploadReceipt, opened: OpenedSyncSpace) throws -> Bool {
        let binding = try requireActiveSyncScope(opened)
        guard let member = try syncMembershipEntity(receipt.version.profileID), member.binding == binding else { return false }
        guard let row = try syncExportRows().first(where: { $0.profileID == receipt.version.profileID && $0.revisionID == receipt.version.revisionID }) else {
            return member.acknowledgedRevisionID == receipt.version.revisionID && member.acknowledgedFingerprint == receipt.fingerprint
        }
        let prepared = try decodeSyncExport(row, opened: opened)
        guard prepared.fingerprint == receipt.fingerprint else { throw LibrarySyncError.conflictingReceipt }
        guard !prepared.retired else { throw LibrarySyncError.conflictingReceipt }
        if prepared.confirmed {
            guard member.acknowledgedRevisionID == receipt.version.revisionID && member.acknowledgedFingerprint == receipt.fingerprint else { throw LibrarySyncError.invalidExport }
            return true
        }
        guard prepared.encrypted.parentRevisionID == member.acknowledgedRevisionID else { throw LibrarySyncError.conflictingReceipt }
        let change = try syncChange(receipt.version.profileID)
        if let change, change.changeID == receipt.version.revisionID,
           change.isTombstone != prepared.encrypted.deleted { throw LibrarySyncError.invalidExport }
        let encodedClock = try prepared.encrypted.clock?.encoded()
        member.acknowledgedRevisionID = receipt.version.revisionID; member.acknowledgedFingerprint = receipt.fingerprint
        member.acknowledgedTombstone = prepared.encrypted.deleted
        member.acknowledgedClock = encodedClock
        member.observedClock = member.acknowledgedClock
        if let change, change.changeID == receipt.version.revisionID { context.delete(change) }
        row.uploadState = "confirmed"
        try save()
        return true
    }
    @discardableResult
    public func releaseConfirmedSyncExport(_ version: SyncRecordVersion, fingerprint: String, opened: OpenedSyncSpace) throws -> Bool {
        let binding = try requireActiveSyncScope(opened)
        guard let member = try syncMembershipEntity(version.profileID), member.binding == binding else { throw LibrarySyncError.belongsToAnotherScope }
        guard let row = try syncExportRows().first(where: { $0.profileID == version.profileID && $0.revisionID == version.revisionID }) else { return false }
        let prepared = try decodeSyncExport(row, opened: opened)
        guard prepared.confirmed, prepared.fingerprint == fingerprint else { throw LibrarySyncError.conflictingReceipt }
        context.delete(row); try save(); return true
    }
    func releaseRetiredSyncExport(_ expected: PreparedLibrarySyncExport, opened: OpenedSyncSpace) throws {
        _ = try requireActiveSyncScope(opened)
        guard let row = try syncExportRows().first(where: { $0.profileID == expected.encrypted.version.profileID }),
              row.uploadState == "retired", try decodeSyncExport(row, opened: opened).encrypted == expected.encrypted else { throw LibrarySyncError.invalidExport }
        context.delete(row); try save()
    }
    private func decodeSyncExport(_ row: StoredLibrarySyncExport, opened: OpenedSyncSpace) throws -> PreparedLibrarySyncExport {
        guard row.accountStorageID == opened.account.storageID, row.spaceID == opened.descriptor.spaceID else { throw LibrarySyncError.belongsToAnotherScope }
        let record = try JSONDecoder().decode(EncryptedSyncRecord.self, from: row.payload)
        guard record.version.profileID == row.profileID, record.version.revisionID == row.revisionID else { throw LibrarySyncError.invalidExport }
        _ = try SyncRecordCipher.open(record, spaceID: opened.descriptor.spaceID, keyID: opened.descriptor.keyID, key: opened.key)
        return PreparedLibrarySyncExport(encrypted: record, confirmed: row.uploadState == "confirmed", retired: row.uploadState == "retired")
    }
}
