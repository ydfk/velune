import Foundation
import SwiftData
#if SWIFT_PACKAGE
import VeluneSync
#endif

public struct LibraryQueueNamespace: Identifiable, Sendable {
    public let accountStorageID: String
    public let accountDigest: String?
    public let spaceID: UUID
    public let memberships: Int
    public let laterChanges: Int
    public let laterDeletions: Int
    public let queued: Int
    public let confirmed: Int
    public let retired: Int
    public let payloadBytes: Int
    public let orphanedExports: Int
    public var id: String { accountStorageID + "." + spaceID.uuidString }
    public var frozen: Int { queued + confirmed + retired }
}
public struct LibraryQueueInventory: Sendable {
    public let active: LibrarySyncBinding?
    public let namespaces: [LibraryQueueNamespace]
    public let frozen: Int
    public let frozenBytes: Int
}

private struct QueueNamespaceBuilder {
    let storageID: String
    let spaceID: UUID
    var digest: String?
    var members = 0, later = 0, deleted = 0, queued = 0, confirmed = 0, retired = 0, bytes = 0, orphans = 0
    var value: LibraryQueueNamespace {
        LibraryQueueNamespace(accountStorageID: storageID, accountDigest: digest, spaceID: spaceID,
            memberships: members, laterChanges: later, laterDeletions: deleted, queued: queued,
            confirmed: confirmed, retired: retired, payloadBytes: bytes, orphanedExports: orphans)
    }
}

extension ProfileLibrary {
    // 同一 actor 内读取归属、后续修改及冻结占用；不需要密钥，也不确认任何版本。
    public func localQueueInventory() throws -> LibraryQueueInventory {
        try Task.checkCancellation()
        let active = try activeSyncBinding(), members = try syncMembershipRows(), exports = try syncExportRows()
        let changes = try pendingSyncChanges()
        var groups: [String: QueueNamespaceBuilder] = [:]
        func key(_ storage: String, _ space: UUID) -> String { storage + "." + space.uuidString }
        func register(_ binding: LibrarySyncBinding) throws {
            let id = key(binding.accountStorageID, binding.spaceID)
            if let existing = groups[id]?.digest, existing != binding.accountDigest { throw LibrarySyncError.invalidMembership }
            if groups[id] == nil { groups[id] = QueueNamespaceBuilder(storageID: binding.accountStorageID, spaceID: binding.spaceID) }
            groups[id]?.digest = binding.accountDigest
        }
        if let active { try register(active) }
        for member in members {
            try register(member.binding)
            groups[key(member.accountStorageID, member.spaceID)]?.members += 1
        }
        var byProfile: [UUID: StoredLibrarySyncExport] = [:]
        for row in exports {
            try Task.checkCancellation()
            guard row.accountStorageID.utf8.count == 64,
                  row.accountStorageID.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }), byProfile[row.profileID] == nil else { throw LibrarySyncError.invalidExport }
            let record = try JSONDecoder().decode(EncryptedSyncRecord.self, from: row.payload)
            guard record.spaceID == row.spaceID, record.version.profileID == row.profileID,
                  record.version.revisionID == row.revisionID else { throw LibrarySyncError.invalidExport }
            byProfile[row.profileID] = row
            let id = key(row.accountStorageID, row.spaceID)
            if groups[id] == nil { groups[id] = QueueNamespaceBuilder(storageID: row.accountStorageID, spaceID: row.spaceID) }
            switch row.uploadState {
            case "queued": groups[id]?.queued += 1
            case "confirmed": groups[id]?.confirmed += 1
            case "retired": groups[id]?.retired += 1
            default: throw LibrarySyncError.invalidExport
            }
            groups[id]?.bytes += row.payload.count
            if !members.contains(where: { $0.profileID == row.profileID && $0.accountStorageID == row.accountStorageID && $0.spaceID == row.spaceID }) { groups[id]?.orphans += 1 }
        }
        for change in changes {
            guard let member = members.first(where: { $0.profileID == change.profileID }) else { continue }
            let frozen = byProfile[change.profileID]
            // 原冻结版本的同一标记不重复计为后续编辑；未加入同步的本机资料也不计入。
            if frozen?.revisionID == change.changeID, frozen?.accountStorageID == member.accountStorageID, frozen?.spaceID == member.spaceID { continue }
            let id = key(member.accountStorageID, member.spaceID)
            groups[id]?.later += 1
            if change.deleted { groups[id]?.deleted += 1 }
        }
        return LibraryQueueInventory(active: active, namespaces: groups.values.map(\.value).sorted { $0.id < $1.id },
            frozen: exports.count, frozenBytes: exports.reduce(0) { $0 + $1.payload.count })
    }
}
