import CryptoKit
import Foundation

enum SyncJournalProbe {
    static func run() async -> String {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("velune-sync-journal-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        var step = "配置校验"
        do {
            let validator = try CoreProfileValidator(directory: directory.appendingPathComponent("validation"))
            let root = directory.appendingPathComponent("library")
            let secrets = KeychainProfileSecrets(service: "dev.velune.prototype.sync-journal")
            let library = try ProfileLibrary(root: root, secrets: secrets, fetcher: SubscriptionDownloader(), validator: validator)
            let profile = try await library.importLocal(name: "同步合成资料", content: Data("rules:\n  - MATCH,DIRECT\n".utf8))
            step = "变更导出"
            _ = try await library.updateNodeCollection(for: profile.id, edit: .favorite(NodeFavorite(group: "Choice", node: "B", kind: "Direct"), enabled: true))
            guard let ticket = try await library.pendingSyncChanges().first,
                  let document = try await library.exportSyncChange(ticket).document else { return "同步日志候选缺失" }
            let key = SymmetricKey(size: .bits256), keyID = UUID()
            let scope = SyncSpace(accountRecordName: "synthetic-local-probe", spaceID: UUID())
            let version = SyncRecordVersion(profileID: profile.id, revisionID: ticket.changeID)
            let encrypted = try SyncRecordCipher.seal(document: JSONEncoder().encode(document), version: version,
                spaceID: scope.spaceID, keyID: keyID, key: key)
            step = "加密队列重开"
            let outbox = try SyncOutboxStore(root: directory.appendingPathComponent("sync"), scope: scope)
            try await outbox.enqueue(encrypted)
            let reopened = try SyncOutboxStore(root: directory.appendingPathComponent("sync"), scope: scope)
            guard try await reopened.pendingRecords() == [encrypted],
                  let data = try SyncRecordCipher.open(encrypted, spaceID: scope.spaceID, keyID: keyID, key: key),
                  try JSONDecoder().decode(LibrarySyncDocument.self, from: data) == document else { return "同步加密恢复不一致" }
            step = "旧回执与墓碑"
            try await library.rename(profile.id, to: "修改后资料")
            guard try await !library.acknowledgeSyncChange(ticket) else { return "旧回执错误清除了新修改" }
            _ = try await library.remove(profile.id)
            let reopenedLibrary = try ProfileLibrary(root: root, secrets: secrets, fetcher: SubscriptionDownloader(), validator: validator)
            let remaining = try await reopenedLibrary.pendingSyncChanges()
            guard let deleted = remaining.first else { return "同步删除墓碑缺失（标记数 0）" }
            guard deleted.profileID == profile.id, deleted.deleted else {
                return "同步删除墓碑缺失（标记数 \(remaining.count)，身份匹配 \(deleted.profileID == profile.id)，删除标志 \(deleted.deleted)）"
            }
            guard try await reopenedLibrary.exportSyncChange(deleted).document == nil else { return "墓碑错误包含正文" }
            let tombstone = try SyncRecordCipher.seal(document: nil,
                version: SyncRecordVersion(profileID: profile.id, revisionID: deleted.changeID),
                spaceID: scope.spaceID, keyID: keyID, key: key)
            try await outbox.enqueue(tombstone)
            guard try await outbox.acknowledge([version]) == 0,
                  try await outbox.pendingRecords() == [tombstone],
                  try await outbox.acknowledge([tombstone.version]) == 1,
                  try await reopenedLibrary.acknowledgeSyncChange(deleted) else { return "同步条件确认不一致" }
            return "变更日志、加密队列重开、旧回执保护与墓碑通过"
        } catch { return "本机同步日志验证失败（\(step)，\(String(reflecting: type(of: error)))）" }
    }
}
