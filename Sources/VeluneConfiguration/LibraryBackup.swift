import Foundation
import SwiftData

private struct StagedBackupProfile {
    let record: ProfileRecord
    let document: LibrarySyncDocument
    var digest: String = ""
    var credentialID: UUID?
}

extension ProfileLibrary {
    public func backupArchive(selecting ids: Set<UUID>) throws -> BackupArchive {
        guard !ids.isEmpty else { throw BackupError.invalidSelection }
        guard ids.count <= BackupLimits.maximumProfiles else { throw BackupError.limitExceeded }
        let selected = try context.fetch(FetchDescriptor<StoredProfile>()).filter { ids.contains($0.id) }
            .sorted { $0.order == $1.order ? $0.id.uuidString < $1.id.uuidString : $0.order < $1.order }
        guard selected.count == ids.count else { throw ProfileLibraryError.notFound }
        var documents: [LibrarySyncDocument] = [], totalBytes = 0
        for profile in selected {
            try Task.checkCancellation()
            let document = try currentSyncDocument(for: profile.id)
            try document.validate(expectedProfileID: profile.id)
            totalBytes += document.yaml.count
            guard totalBytes <= BackupLimits.maximumPlaintextBytes else { throw BackupError.limitExceeded }
            documents.append(document)
        }
        let archive = BackupArchive(profiles: documents)
        _ = try archive.encoded()
        return archive
    }

    public func restoreBackup(_ request: BackupRestoreRequest) async throws -> BackupRestoreResult {
        guard try request.archive.fingerprint() == request.fingerprint else { throw BackupError.stalePreview }
        guard !request.selectedIDs.isEmpty, request.selectedIDs.isSubset(of: Set(request.archive.profiles.map(\.profileID))) else { throw BackupError.invalidSelection }
        try checkRestoreScope(request)
        let documents = request.archive.profiles.filter { request.selectedIDs.contains($0.profileID) }
            .sorted { $0.order == $1.order ? $0.profileID.uuidString < $1.profileID.uuidString : $0.order < $1.order }
        guard let offlineValidator = validator as? any BackupProfileValidating else { throw BackupError.offlineValidationUnavailable }
        var needsPreparation = Set<UUID>()
        for document in documents {
            try Task.checkCancellation()
            if try await offlineValidator.validateForBackupRestore(document.yaml) == .needsResources { needsPreparation.insert(document.profileID) }
            try Task.checkCancellation()
            try checkRestoreScope(request)
        }
        try Task.checkCancellation()
        try checkRestoreScope(request)
        return try commitBackupRestore(documents, binding: request.joinCurrentSync ? request.expectedBinding : nil, needsPreparation: needsPreparation)
    }

    private func checkRestoreScope(_ request: BackupRestoreRequest) throws {
        guard request.joinCurrentSync else { return }
        guard let binding = request.expectedBinding, try activeSyncBinding() == binding else { throw BackupError.scopeChanged }
    }
    private func commitBackupRestore(_ documents: [LibrarySyncDocument], binding: LibrarySyncBinding?, needsPreparation: Set<UUID>) throws -> BackupRestoreResult {
        let existing = try context.fetch(FetchDescriptor<StoredProfile>())
        let previousOrder = existing.map(\.order).max() ?? -1
        guard previousOrder >= -1, previousOrder <= 1_000_000 - documents.count else { throw BackupError.limitExceeded }
        let nextOrder = previousOrder + 1
        var staged = documents.enumerated().map { offset, document in
            StagedBackupProfile(record: ProfileRecord(id: UUID(), name: document.name, source: document.source,
                revisionID: UUID(), updatedAt: Date(), order: nextOrder + offset, usage: nil), document: document)
        }
        let ids = Set(staged.map { $0.record.id })
        guard ids.count == staged.count, ids.isDisjoint(with: Set(existing.map(\.id))) else { throw BackupError.storage }
        // 先提交原文清理意图。进程若在外部文件或钥匙串写入期间退出，重开后仍能收尾。
        for id in ids { context.insert(PendingProfileRemoval(profileID: id, removeSecret: false)) }
        try save()
        do {
            // 所有外部写入完成前不修改资料模型，避免凭据日志的 save 提交半批资料。
            for index in staged.indices {
                try Task.checkCancellation()
                let record = staged[index].record
                staged[index].digest = try files.write(staged[index].document.yaml, profile: record.id, revision: record.revisionID)
                if let source = staged[index].document.subscriptionURL { staged[index].credentialID = try journalNewCredential(source) }
            }
            try Task.checkCancellation()
            for item in staged {
                let row = try StoredProfile(record: item.record, digest: item.digest, etag: nil)
                row.sourceCredentialID = item.credentialID; context.insert(row)
                let collection = item.document.collection.copied(to: item.record.id, revisionID: UUID())
                context.insert(StoredNodeCollection(profileID: item.record.id, payload: try JSONEncoder().encode(collection)))
                try markSyncChange(item.record.id)
                try attachNewProfileToSyncScope(item.record.id, binding: binding)
            }
            for row in try context.fetch(FetchDescriptor<PendingProfileRemoval>()) where ids.contains(row.profileID) { context.delete(row) }
            let usedCredentials = Set(staged.compactMap(\.credentialID))
            for row in try context.fetch(FetchDescriptor<PendingCredentialCleanup>()) where usedCredentials.contains(row.referenceID) { context.delete(row) }
            try Task.checkCancellation()
            try save()
            // 提交点之后不把迟到的取消回报成“未恢复”；调用者仍须展示这份成功结果。
            return BackupRestoreResult(profileIDs: staged.map { $0.record.id }, joinedSync: binding != nil,
                needsPreparation: staged.filter { needsPreparation.contains($0.document.profileID) }.map { $0.record.id })
        } catch {
            context.rollback()
            _ = try? retryRemovalCleanup()
            throw error
        }
    }
}
