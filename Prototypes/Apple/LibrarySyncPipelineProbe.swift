import CryptoKit
import Foundation

enum LibrarySyncPipelineProbe {
    static func run() async -> String {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("velune-sync-pipeline-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        do {
            let validator = try CoreProfileValidator(directory: root.appendingPathComponent("validation"))
            let libraryRoot = root.appendingPathComponent("library")
            let secrets = KeychainProfileSecrets(service: "dev.velune.prototype.pipeline")
            let library = try ProfileLibrary(root: libraryRoot, secrets: secrets, fetcher: SubscriptionDownloader(), validator: validator)
            let yaml = Data("rules:\n  - MATCH,DIRECT\n".utf8)
            let profile = try await library.importLocal(name: "Before sync", content: yaml)
            let local = try await library.importLocal(name: "Device only", content: yaml)
            try await library.select(local.id)
            let account = try SyncAccountIdentity(containerIdentifier: "iCloud.dev.velune.prototype", accountRecordName: "synthetic-pipeline-owner")
            let key = SymmetricKey(size: .bits256), descriptor = try SyncSpaceDescriptor.create(account: account, key: key)
            let opened = OpenedSyncSpace(account: account, descriptor: descriptor, key: key)
            try await library.enableSyncScope(opened, enrolling: [profile.id])
            let outbox = try SyncOutboxStore(root: root.appendingPathComponent("outbox"), scope: descriptor.scope)
            let pipeline = try LibrarySyncCoordinator(library: library, store: outbox, opened: opened)
            _ = try await pipeline.runOnce()
            guard let first = try await outbox.pendingRecords().first else { return "资料同步未生成加密版本" }
            try await library.rename(profile.id, to: "After sync")
            _ = try await pipeline.runOnce()
            guard try await outbox.pendingRecords() == [first] else { return "上传期间的新编辑覆盖了冻结版本" }
            let gate = CloudSyncEventGate(store: outbox)
            let firstAsset = try CloudRecordCodec.prepare(first, directory: root.appendingPathComponent("assets"))
            guard try await gate.resolveSaveConflict(firstAsset.record, sent: first) == .uploaded else { return "冻结上传回执重放未恢复" }
            _ = try await pipeline.runOnce()
            guard let second = try await outbox.pendingRecords().first,
                  second.parentRevisionID == first.version.revisionID,
                  let plaintext = try SyncRecordCipher.open(second, spaceID: descriptor.spaceID, keyID: descriptor.keyID, key: key),
                  try JSONDecoder().decode(LibrarySyncDocument.self, from: plaintext).name == "After sync" else { return "资料同步父版本或新编辑不一致" }
            let secondAsset = try CloudRecordCodec.prepare(second, directory: root.appendingPathComponent("assets"))
            try await gate.uploaded(secondAsset.record)
            let receipt = try requireReceipt(await outbox.uploadReceipts().first)
            guard try await library.confirmSyncUpload(receipt, opened: opened) else { return "资料同步回执未确认" }
            let reopened = try ProfileLibrary(root: libraryRoot, secrets: secrets, fetcher: SubscriptionDownloader(), validator: validator)
            let restored = try LibrarySyncCoordinator(library: reopened, store: outbox, opened: opened)
            let result = try await restored.runOnce()
            guard result.outboundRecords == 0, result.pendingLocalProfiles == 0,
                  try await reopened.selectedProfileID() == local.id,
                  try await reopened.syncMembership(for: local.id) == nil,
                  try await reopened.syncMembership(for: profile.id)?.acknowledgedRevisionID == second.version.revisionID,
                  try await reopened.preparedSyncExports(opened).isEmpty else { return "资料同步恢复或设备选择隔离失败" }
            return "资料归属、冻结密文、父版本及丢回执恢复通过"
        } catch { return "资料库同步链路失败（\(String(reflecting: type(of: error)))）" }
    }
    private static func requireReceipt(_ value: SyncUploadReceipt?) throws -> SyncUploadReceipt {
        guard let value else { throw LibrarySyncError.conflictingReceipt }
        return value
    }
}
