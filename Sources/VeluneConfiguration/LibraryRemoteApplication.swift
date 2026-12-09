import Foundation
import SwiftData
#if SWIFT_PACKAGE
import VeluneSync
#endif

public enum LibraryRemoteApplyResult: Sendable, Equatable {
    case applied(conflictCopies: Int)
    case deferredLocalChanges
}

extension ProfileLibrary {
    public func validateRemoteSyncBody(_ body: Data?, profileID: UUID, opened: OpenedSyncSpace) async throws {
        _ = try requireActiveSyncScope(opened)
        if let body {
            let document = try JSONDecoder().decode(LibrarySyncDocument.self, from: body)
            try document.validate(expectedProfileID: profileID)
            try await validate(document.yaml)
        }
        _ = try requireActiveSyncScope(opened)
    }

    // 远端只改变资料库；不会调用连接驱动、覆盖运行快照或选择远端的当前资料。
    public func applyRemoteSyncFrontier(_ records: [EncryptedSyncRecord], opened: OpenedSyncSpace) async throws -> LibraryRemoteApplyResult {
        let binding = try requireActiveSyncScope(opened)
        let remote = try records.map { try LibraryRemoteHead.decode($0, opened: opened) }
        guard let id = remote.first?.version.profileID, remote.allSatisfy({ $0.version.profileID == id }) else { throw LibrarySyncError.invalidRemote }
        for head in remote { if let document = head.document { try await validate(document.yaml) } }
        _ = try requireActiveSyncScope(opened)
        if try syncChange(id) != nil || syncExportRows().contains(where: { $0.profileID == id }) { return .deferredLocalChanges }
        let member = try syncMembershipEntity(id)
        if let member, member.binding != binding { throw LibrarySyncError.belongsToAnotherScope }
        let profile = try context.fetch(FetchDescriptor<StoredProfile>()).first { $0.id == id }
        if profile != nil && member == nil { throw LibrarySyncError.identityCollision }
        var heads = remote
        if let member {
            if let revision = member.acknowledgedRevisionID, let fingerprint = member.acknowledgedFingerprint {
                guard let encoded = member.acknowledgedClock else { throw LibrarySyncError.legacyCausalContext }
                guard member.acknowledgedTombstone || profile != nil else { throw LibrarySyncError.invalidMembership }
                heads.append(LibraryRemoteHead(version: SyncRecordVersion(profileID: id, revisionID: revision), fingerprint: fingerprint,
                    clock: try SyncCausalClock.decode(encoded), document: member.acknowledgedTombstone ? nil : try currentSyncDocument(for: id)))
            } else if let seed = try conflictRows().first(where: { $0.copyID == id && $0.accountStorageID == binding.accountStorageID && $0.spaceID == binding.spaceID }), profile != nil {
                heads.append(LibraryRemoteHead(version: SyncRecordVersion(profileID: id, revisionID: seed.seedRevisionID), fingerprint: seed.seedFingerprint,
                    clock: try SyncCausalClock.decode(seed.seedClock), document: try currentSyncDocument(for: id)))
            } else { throw LibrarySyncError.identityCollision }
        }
        let resolution = try LibraryRemoteResolution(heads: heads)
        return try commitRemoteResolution(resolution, binding: binding, member: member)
    }

    func conflictRows() throws -> [StoredLibrarySyncConflict] { try context.fetch(FetchDescriptor<StoredLibrarySyncConflict>()) }
}
