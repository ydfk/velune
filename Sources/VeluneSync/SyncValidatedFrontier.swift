import CryptoKit
import Foundation

extension SyncOutboxStore {
    // 先认证头与正文，再执行领域校验。只有通过校验的版本才有资格裁剪旧候选。
    public func stageValidatedCandidate(_ received: ReceivedSyncRecord, keyID: UUID, key: SymmetricKey,
        blocking version: SyncRecordVersion? = nil, validateBody: @Sendable (Data?) async throws -> Void) async throws {
        try validate(received)
        guard received.encrypted.schemaVersion == 2, let clock = received.encrypted.clock else { throw SyncStoreError.invalidRecord }
        let body = try SyncRecordCipher.open(received.encrypted, spaceID: scope.spaceID, keyID: keyID, key: key)
        try await validateBody(body)
        try Task.checkCancellation()
        let existing = try candidateRows(), snapshots = try candidates()
        let sameProfile = snapshots.filter { $0.received.encrypted.version.profileID == received.encrypted.version.profileID && $0.validationState != nil }
        var dominated = false, obsolete = Set<String>()
        for item in sameProfile {
            _ = try SyncRecordCipher.open(item.received.encrypted, spaceID: scope.spaceID, keyID: keyID, key: key)
            guard let previous = item.received.encrypted.clock else { throw SyncStoreError.corruptStore }
            switch clock.relation(to: previous) {
            case .precedes: dominated = true
            case .succeeds: obsolete.insert(item.id)
            case .equal, .concurrent: break
            }
        }
        let id = candidateKey(received)
        if dominated { obsolete.insert(id) }
        let found = existing.first { $0.candidateKey == id }
        if let found {
            guard try JSONDecoder().decode(EncryptedSyncRecord.self, from: found.payload) == received.encrypted else { throw SyncStoreError.corruptStore }
        }
        let payload = try JSONEncoder().encode(received.encrypted)
        let retained = existing.filter { !obsolete.contains($0.candidateKey) }
        let adding = !dominated && !retained.contains { $0.candidateKey == id }
        guard retained.count + (adding ? 1 : 0) <= Self.maximumCandidates,
              retained.reduce(0, { $0 + $1.payload.count }) + (adding ? payload.count : 0) <= Self.maximumCandidateBytes else { throw SyncStoreError.budgetExceeded }
        let blocked = try blockedRows()
        if let version, !blocked.contains(where: { $0.versionKey == version.storageKey }), blocked.count >= Self.maximumRecords { throw SyncStoreError.budgetExceeded }
        for row in existing where obsolete.contains(row.candidateKey) { context.delete(row) }
        if !dominated {
            if let found {
                if found.validationState == nil { found.validationState = "validated" }
            } else {
                let row = StoredSyncCandidate(key: id, payload: payload, systemFields: received.systemFields)
                row.validationState = "validated"; context.insert(row)
            }
        }
        if let version, !blocked.contains(where: { $0.versionKey == version.storageKey }) { context.insert(StoredSyncBlockedVersion(version)) }
        try save()
    }

    public func pendingValidatedFrontiers() throws -> [[SyncCandidate]] {
        let groups = Dictionary(grouping: try candidates().filter { $0.validationState != nil }, by: { $0.received.encrypted.version.profileID })
        return groups.values.filter { $0.contains { $0.validationState == "validated" } }
            .map { $0.sorted { $0.id < $1.id } }.sorted { $0[0].id < $1[0].id }
    }

    // 已应用的最大版本仍保留密文正文，后续出现并发分支时可恢复双方内容。
    public func markCandidatesApplied(_ candidates: [SyncCandidate]) throws {
        let rows = try candidateRows()
        let targets = try candidates.map { candidate in
            guard let row = rows.first(where: { $0.candidateKey == candidate.id }), row.validationState != nil else { throw SyncStoreError.invalidRecord }
            return row
        }
        for row in targets { row.validationState = "applied" }
        try save()
    }
}
