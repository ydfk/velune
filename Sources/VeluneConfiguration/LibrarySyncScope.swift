import Foundation
import SwiftData
#if SWIFT_PACKAGE
import VeluneSync
#endif

extension ProfileLibrary {
    public func activeSyncBinding() throws -> LibrarySyncBinding? {
        guard let state = try context.fetch(FetchDescriptor<LibraryDeviceState>()).first else { return nil }
        if state.syncAccountStorageID == nil && state.syncAccountDigest == nil && state.syncSpaceID == nil { return nil }
        guard let id = state.syncAccountStorageID, let digest = state.syncAccountDigest, let space = state.syncSpaceID else { throw LibrarySyncError.invalidMembership }
        let binding = LibrarySyncBinding(accountStorageID: id, accountDigest: digest, spaceID: space)
        guard binding.isValid else { throw LibrarySyncError.invalidMembership }
        return binding
    }

    // 仅在用户明确启用该空间并选择已有资料后调用；不重新归属另一账号的资料。
    public func enableSyncScope(_ opened: OpenedSyncSpace, enrolling profileIDs: [UUID]) throws {
        try opened.descriptor.verify(key: opened.key, account: opened.account)
        let binding = LibrarySyncBinding(opened)
        guard Set(profileIDs).count == profileIDs.count else { throw LibrarySyncError.invalidMembership }
        let memberships = try syncMembershipRows()
        for id in profileIDs {
            _ = try entity(id)
            if let member = memberships.first(where: { $0.profileID == id }), member.binding != binding { throw LibrarySyncError.belongsToAnotherScope }
        }
        let replicaID = try replicaIdentity.load(binding: binding)
        do {
            let namespace = binding.accountStorageID + "." + binding.spaceID.uuidString.lowercased()
            if let replica = try context.fetch(FetchDescriptor<StoredLibrarySyncReplica>()).first(where: { $0.namespaceKey == namespace }) {
                replica.replicaID = replicaID
            } else {
                let replica = StoredLibrarySyncReplica(binding: binding); replica.replicaID = replicaID
                context.insert(replica)
            }
            for id in profileIDs where !memberships.contains(where: { $0.profileID == id }) {
                context.insert(StoredLibrarySyncMembership(profileID: id, binding: binding))
                if try syncChange(id) == nil { try markSyncChange(id) }
            }
            let state = try deviceState()
            state.syncAccountStorageID = binding.accountStorageID; state.syncAccountDigest = binding.accountDigest; state.syncSpaceID = binding.spaceID
            try save()
        } catch { context.rollback(); throw error }
    }

    public func disableSyncScope(expected: LibrarySyncBinding) throws {
        guard let active = try activeSyncBinding() else { return }
        guard active == expected else { throw LibrarySyncError.scopeDisabled }
        let state = try deviceState()
        state.syncAccountStorageID = nil; state.syncAccountDigest = nil; state.syncSpaceID = nil
        try save()
    }
    public func syncMembership(for profileID: UUID) throws -> LibrarySyncMembershipStatus? {
        guard let row = try syncMembershipEntity(profileID) else { return nil }
        return LibrarySyncMembershipStatus(profileID: profileID, binding: row.binding,
            acknowledgedRevisionID: row.acknowledgedRevisionID, acknowledgedTombstone: row.acknowledgedTombstone)
    }
    public func syncWorkProfileIDs(_ opened: OpenedSyncSpace) throws -> [UUID] {
        let binding = try requireActiveSyncScope(opened)
        let members = Set(try syncMembershipRows().filter { $0.binding == binding }.map(\.profileID))
        let dirty = Set(try pendingSyncChanges().map(\.profileID))
        let reserved = Set(try syncExportRows().map(\.profileID))
        return members.intersection(dirty.union(reserved)).sorted { $0.uuidString < $1.uuidString }
    }
    func requireActiveSyncScope(_ opened: OpenedSyncSpace) throws -> LibrarySyncBinding {
        try opened.descriptor.verify(key: opened.key, account: opened.account)
        let expected = LibrarySyncBinding(opened)
        guard try activeSyncBinding() == expected else { throw LibrarySyncError.scopeDisabled }
        return expected
    }
    // 使用导入开始时捕获的归属；异步下载期间切换账号不会把旧操作挂到新账号。
    func attachNewProfileToSyncScope(_ id: UUID, binding: LibrarySyncBinding?) throws {
        guard let binding else { return }
        guard binding.isValid else { throw LibrarySyncError.invalidMembership }
        guard try syncMembershipEntity(id) == nil else { throw LibrarySyncError.invalidMembership }
        context.insert(StoredLibrarySyncMembership(profileID: id, binding: binding))
    }
    func syncReplicaID(_ binding: LibrarySyncBinding) throws -> UUID {
        let key = binding.accountStorageID + "." + binding.spaceID.uuidString.lowercased()
        guard let replica = try context.fetch(FetchDescriptor<StoredLibrarySyncReplica>()).first(where: { $0.namespaceKey == key }) else { throw LibrarySyncError.invalidMembership }
        let id = try replicaIdentity.load(binding: binding)
        // 资料库备份恢复后可以轮换副本，但不能清零旧分量；已有因果时钟继续作为合并基线。
        replica.replicaID = id
        return id
    }
    func syncMembershipEntity(_ id: UUID) throws -> StoredLibrarySyncMembership? {
        try syncMembershipRows().first { $0.profileID == id }
    }
    func syncMembershipRows() throws -> [StoredLibrarySyncMembership] {
        let rows = try context.fetch(FetchDescriptor<StoredLibrarySyncMembership>())
        guard rows.allSatisfy({ $0.binding.isValid && (($0.acknowledgedRevisionID == nil) == ($0.acknowledgedFingerprint == nil)) }) else { throw LibrarySyncError.invalidMembership }
        return rows
    }
    func syncExportRows() throws -> [StoredLibrarySyncExport] {
        let rows = try context.fetch(FetchDescriptor<StoredLibrarySyncExport>())
        guard rows.count <= SyncOutboxStore.maximumRecords,
              rows.reduce(0, { $0 + $1.payload.count }) <= SyncOutboxStore.maximumPayloadBytes,
              rows.allSatisfy({ ["queued", "confirmed", "retired"].contains($0.uploadState) && $0.payload.count <= (SyncRecordCipher.maximumDocumentBytes + 28) * 2 }) else { throw LibrarySyncError.invalidExport }
        return rows
    }
}
