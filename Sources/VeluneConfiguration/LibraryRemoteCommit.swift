import CryptoKit
import Foundation
import SwiftData
#if SWIFT_PACKAGE
import VeluneSync
#endif

private struct StagedRemoteDocument {
    let document: LibrarySyncDocument
    let digest: String
    let credentialID: UUID?
}

extension ProfileLibrary {
    func commitRemoteResolution(_ resolution: LibraryRemoteResolution, binding: LibrarySyncBinding, member: StoredLibrarySyncMembership?) throws -> LibraryRemoteApplyResult {
        let winner = resolution.winner, id = winner.version.profileID
        var observed = resolution.observed
        if let previous = member?.observedClock { observed = try observed.merging(SyncCausalClock.decode(previous)) }
        let observedBytes = try observed.encoded(), winnerClock = try winner.clock.encoded()
        let existingConflicts = try conflictRows()
        var derived: [(LibraryRemoteHead, LibrarySyncDocument)] = []
        var arrivedFirst: [(LibraryRemoteHead, UUID)] = []
        for head in resolution.copies {
            let document = try head.conflictDocument(binding: binding)
            if existingConflicts.contains(where: { $0.copyID == document.profileID }) { continue }
            let present = try context.fetch(FetchDescriptor<StoredProfile>()).contains { $0.id == document.profileID }
            if let existing = try syncMembershipEntity(document.profileID) {
                guard existing.binding == binding, existing.acknowledgedRevisionID != nil, let encoded = existing.acknowledgedClock else { throw LibrarySyncError.identityCollision }
                let relation = try SyncCausalClock.decode(encoded).relation(to: head.clock)
                guard relation == .succeeds || relation == .equal,
                      existing.acknowledgedTombstone ? !present : present else { throw LibrarySyncError.identityCollision }
                // 已保留的副本或其墓碑可能先于原资料到达；保留其后继内容，不重复派生或复活。
                arrivedFirst.append((head, document.profileID)); continue
            }
            guard !present else { throw LibrarySyncError.identityCollision }
            derived.append((head, document))
        }
        var createdFiles: [(UUID, UUID)] = []
        do {
            // 所有外部写入均在修改模型之前完成；凭据清理日志可单独提交而不会带入半套模型更新。
            var staged: [StagedRemoteDocument] = []
            for (_, document) in derived { staged.append(try stageRemoteDocument(document, createdFiles: &createdFiles)) }
            if let document = winner.document { staged.append(try stageRemoteDocument(document, createdFiles: &createdFiles)) }
            for item in staged { try installRemoteDocument(item) }
            if winner.document == nil { try installRemoteTombstone(id) }
            let membership = member ?? StoredLibrarySyncMembership(profileID: id, binding: binding)
            if member == nil { context.insert(membership) }
            membership.acknowledgedRevisionID = winner.version.revisionID
            membership.acknowledgedFingerprint = winner.fingerprint
            membership.acknowledgedTombstone = winner.document == nil
            membership.acknowledgedClock = winnerClock; membership.observedClock = observedBytes
            for (head, document) in derived {
                let copyMember = StoredLibrarySyncMembership(profileID: document.profileID, binding: binding)
                copyMember.observedClock = try head.clock.encoded()
                context.insert(copyMember)
                context.insert(try StoredLibrarySyncConflict(copyID: document.profileID, binding: binding, origin: head))
            }
            for (head, copyID) in arrivedFirst {
                let row = try StoredLibrarySyncConflict(copyID: copyID, binding: binding, origin: head)
                row.handledAt = Date(); context.insert(row)
            }
            try save()
        } catch {
            context.rollback()
            for (profile, revision) in createdFiles { try? files.remove(profile: profile, revision: revision) }
            throw error
        }
        // 清理失败仍保留日志；已提交的远端版本不因此回退或再次制造副本。
        _ = try? retryRemovalCleanup()
        return .applied(conflictCopies: derived.count)
    }

    private func stageRemoteDocument(_ document: LibrarySyncDocument, createdFiles: inout [(UUID, UUID)]) throws -> StagedRemoteDocument {
        try document.validate(expectedProfileID: document.profileID)
        let digest = SHA256.hash(data: document.yaml).map { String(format: "%02x", $0) }.joined()
        let path = files.url(profile: document.profileID, revision: document.sourceRevisionID)
        if FileManager.default.fileExists(atPath: path.path) {
            _ = try files.read(profile: document.profileID, revision: document.sourceRevisionID, expectedDigest: digest)
        } else {
            _ = try files.write(document.yaml, profile: document.profileID, revision: document.sourceRevisionID)
            createdFiles.append((document.profileID, document.sourceRevisionID))
        }
        var credential: UUID?
        if let source = document.subscriptionURL {
            let previous = try context.fetch(FetchDescriptor<StoredProfile>()).first { $0.id == document.profileID }
            let reference = previous.map { $0.sourceCredentialID ?? $0.id }
            if let reference, previous?.source == ProfileSourceKind.subscription.rawValue, (try? secrets.source(for: reference)) == source { credential = reference }
            else { credential = try journalNewCredential(source) }
        }
        return StagedRemoteDocument(document: document, digest: digest, credentialID: credential)
    }

    private func installRemoteDocument(_ staged: StagedRemoteDocument) throws {
        let document = staged.document, id = document.profileID
        let previous = try context.fetch(FetchDescriptor<StoredProfile>()).first { $0.id == id }
        if let previous, previous.source == ProfileSourceKind.subscription.rawValue {
            let reference = previous.sourceCredentialID ?? id
            if reference != staged.credentialID { try scheduleRetiredCredential(reference) }
        }
        // 删除后的恢复不能继承整目录清理任务，否则清理会移除刚恢复的正文。
        for removal in try context.fetch(FetchDescriptor<PendingProfileRemoval>()) where removal.profileID == id {
            if removal.removeSecret { try scheduleRetiredCredential(removal.secretReferenceID ?? id) }
            context.delete(removal)
        }
        if let previous {
            previous.name = document.name; previous.source = document.source.rawValue
            previous.revisionID = document.sourceRevisionID; previous.digest = staged.digest
            previous.order = document.order; previous.updatedAt = Date(); previous.etag = nil; previous.encodedUsage = nil
            previous.sourceCredentialID = staged.credentialID
        } else {
            let record = ProfileRecord(id: id, name: document.name, source: document.source, revisionID: document.sourceRevisionID,
                updatedAt: Date(), order: document.order, usage: nil)
            let row = try StoredProfile(record: record, digest: staged.digest, etag: nil)
            row.sourceCredentialID = staged.credentialID; context.insert(row)
        }
        let payload = try JSONEncoder().encode(document.collection)
        if let collection = try nodeCollectionEntity(id) { collection.payload = payload }
        else { context.insert(StoredNodeCollection(profileID: id, payload: payload)) }
        for cleanup in try context.fetch(FetchDescriptor<PendingCredentialCleanup>()) where cleanup.referenceID == staged.credentialID { context.delete(cleanup) }
    }

    private func installRemoteTombstone(_ id: UUID) throws {
        guard let profile = try context.fetch(FetchDescriptor<StoredProfile>()).first(where: { $0.id == id }) else { return }
        if let collection = try nodeCollectionEntity(id) { context.delete(collection) }
        let state = try deviceState()
        if state.selectedProfileID == id { state.selectedProfileID = nil }
        let subscription = profile.source == ProfileSourceKind.subscription.rawValue
        context.insert(PendingProfileRemoval(profileID: id, removeSecret: subscription, secretReferenceID: subscription ? profile.sourceCredentialID ?? id : nil))
        context.delete(profile)
    }
}
