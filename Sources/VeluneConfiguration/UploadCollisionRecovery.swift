import CryptoKit
import Foundation
import SwiftData
#if SWIFT_PACKAGE
import VeluneSync
#endif

public struct UploadCollisionSummary: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let name: String
    public let remoteVersions: Int
}
public struct UploadCollisionToken: Equatable, Sendable {
    public let profileID: UUID
    public let fingerprint: String
}
public struct UploadCollisionBranch: Identifiable, Sendable {
    public let id: String
    public let document: LibrarySyncDocument?
}
public struct UploadCollisionPreview: Sendable {
    public let token: UploadCollisionToken
    public let current: LibrarySyncDocument?
    public let frozen: LibrarySyncDocument?
    public let remote: [UploadCollisionBranch]
}

private struct UploadCollisionPlan {
    let token: UploadCollisionToken
    let current: LibrarySyncDocument?
    let local: LibraryRemoteHead
    let remote: [LibraryRemoteHead]
    let observed: SyncCausalClock
}

extension ProfileLibrary {
    func uploadCollisionSummaries(_ inputs: [SyncUploadCollisionInput], opened: OpenedSyncSpace) throws -> [UploadCollisionSummary] {
        _ = try requireActiveSyncScope(opened)
        let profiles = try records(), exports = try preparedSyncExports(opened)
        return inputs.compactMap { input in
            guard !input.remote.isEmpty, exports.contains(where: { $0.encrypted == input.local && !$0.confirmed && !$0.retired }) else { return nil }
            return UploadCollisionSummary(id: input.local.version.profileID,
                name: profiles.first(where: { $0.id == input.local.version.profileID })?.name ?? "已删除配置",
                remoteVersions: input.remote.count)
        }
    }
    func uploadCollisionPreview(_ input: SyncUploadCollisionInput, opened: OpenedSyncSpace) throws -> UploadCollisionPreview {
        let plan = try collisionPlan(input, opened: opened)
        return UploadCollisionPreview(token: plan.token, current: plan.current, frozen: plan.local.document,
            remote: plan.remote.map { UploadCollisionBranch(id: $0.fingerprint, document: $0.document) })
    }

    // 调用者先停止并排空传输，使候选集合稳定；异步核心检查后再次核对资料库令牌。
    func recoverUploadCollision(_ expected: UploadCollisionToken, input: SyncUploadCollisionInput, opened: OpenedSyncSpace) async throws {
        let plan = try collisionPlan(input, opened: opened)
        guard expected == plan.token else { throw ProfileLibraryError.revisionConflict }
        for document in [plan.current, plan.local.document] + plan.remote.map(\.document) {
            if let document { try await validate(document.yaml) }
        }
        try Task.checkCancellation()
        let current = try collisionPlan(input, opened: opened)
        guard current.token == plan.token else { throw ProfileLibraryError.revisionConflict }
        let binding = try requireActiveSyncScope(opened)
        guard let member = try syncMembershipEntity(expected.profileID), member.binding == binding,
              let row = try syncExportRows().first(where: { $0.profileID == expected.profileID && $0.uploadState == "queued" }) else { throw LibrarySyncError.invalidExport }
        let winner = try LibraryRemoteResolution(heads: current.remote).winner
        var preserved = current.current.map { [$0] } ?? [], createdFiles: [(UUID, UUID)] = []
        do {
            for head in current.remote + [current.local] {
                guard let document = head.document, !preserved.contains(where: { $0.sameUserContent(as: document) }) else { continue }
                try preserveCollisionBranch(head, binding: binding, createdFiles: &createdFiles)
                preserved.append(document)
            }
            member.acknowledgedRevisionID = winner.version.revisionID
            member.acknowledgedFingerprint = winner.fingerprint
            member.acknowledgedTombstone = winner.document == nil
            member.acknowledgedClock = try winner.clock.encoded()
            member.observedClock = try current.observed.encoded()
            // 退休状态本身就是跨库清理日志；原文与新变更同一次提交，不提前丢弃旧密文。
            row.uploadState = "retired"
            try markSyncChange(expected.profileID, deleted: current.current == nil)
            try save()
        } catch {
            context.rollback()
            for (profile, revision) in createdFiles { try? files.remove(profile: profile, revision: revision) }
            throw error
        }
    }

    private func collisionPlan(_ input: SyncUploadCollisionInput, opened: OpenedSyncSpace) throws -> UploadCollisionPlan {
        let binding = try requireActiveSyncScope(opened), id = input.local.version.profileID
        guard !input.remote.isEmpty, input.remote.allSatisfy({ $0.version == input.local.version && $0 != input.local }),
              let reservation = try preparedSyncExports(opened).first(where: { $0.encrypted == input.local }), !reservation.retired, !reservation.confirmed,
              let member = try syncMembershipEntity(id), member.binding == binding,
              let change = try syncChange(id)?.token else { throw ProfileLibraryError.revisionConflict }
        let local = try LibraryRemoteHead.decode(input.local, opened: opened)
        let remote = try input.remote.map { try LibraryRemoteHead.decode($0, opened: opened) }.sorted { $0.fingerprint < $1.fingerprint }
        let present = try records().contains { $0.id == id }
        guard present != change.deleted else { throw LibrarySyncError.invalidExport }
        let document = change.deleted ? nil : try currentSyncDocument(for: id)
        let observed = try ([local] + remote).reduce(try member.observedClock.map(SyncCausalClock.decode) ?? SyncCausalClock()) { try $0.merging($1.clock) }
        let encoder = JSONEncoder(); encoder.outputFormatting = .sortedKeys
        let content = try document.map { try encoder.encode($0) } ?? Data()
        let material = [binding.accountStorageID, binding.spaceID.uuidString, opened.descriptor.keyID.uuidString,
            local.fingerprint, change.changeID.uuidString, change.deleted.description,
            member.acknowledgedRevisionID?.uuidString ?? "", member.acknowledgedFingerprint ?? "",
            member.acknowledgedClock?.base64EncodedString() ?? "", member.observedClock?.base64EncodedString() ?? "",
            SHA256.hash(data: content).map { String(format: "%02x", $0) }.joined()] + remote.map(\.fingerprint)
        let fingerprint = SHA256.hash(data: try encoder.encode(material)).map { String(format: "%02x", $0) }.joined()
        return UploadCollisionPlan(token: UploadCollisionToken(profileID: id, fingerprint: fingerprint), current: document,
            local: local, remote: remote, observed: observed)
    }

    private func preserveCollisionBranch(_ head: LibraryRemoteHead, binding: LibrarySyncBinding, createdFiles: inout [(UUID, UUID)]) throws {
        let document = try head.conflictDocument(binding: binding)
        if let mapping = try conflictRows().first(where: { $0.copyID == document.profileID }) {
            guard mapping.accountStorageID == binding.accountStorageID, mapping.spaceID == binding.spaceID,
                  mapping.originProfileID == head.version.profileID, mapping.seedFingerprint == head.fingerprint else { throw LibrarySyncError.identityCollision }
            return
        }
        let present = try records().contains { $0.id == document.profileID }
        if let member = try syncMembershipEntity(document.profileID) {
            guard member.binding == binding, member.acknowledgedRevisionID != nil, let encoded = member.acknowledgedClock else { throw LibrarySyncError.identityCollision }
            let relation = try SyncCausalClock.decode(encoded).relation(to: head.clock)
            guard relation == .succeeds || relation == .equal, member.acknowledgedTombstone ? !present : present else { throw LibrarySyncError.identityCollision }
            let mapping = try StoredLibrarySyncConflict(copyID: document.profileID, binding: binding, origin: head)
            mapping.handledAt = Date(); context.insert(mapping)
            return
        }
        guard !present else { throw LibrarySyncError.identityCollision }
        let staged = try stageRemoteDocument(document, createdFiles: &createdFiles)
        try installRemoteDocument(staged)
        let member = StoredLibrarySyncMembership(profileID: document.profileID, binding: binding)
        member.observedClock = try head.clock.encoded(); context.insert(member)
        context.insert(try StoredLibrarySyncConflict(copyID: document.profileID, binding: binding, origin: head))
    }
}
