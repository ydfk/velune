import CloudKit
import CryptoKit
import Foundation

// 仅构造 SDK 记录和本地资产，不创建 CKContainer、不访问账号或上传云端。
enum CloudTransportProbe {
    static func run() async -> String {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("velune-cloud-transfer-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        do {
            let scope = SyncSpace(accountRecordName: "synthetic-transport-probe", spaceID: UUID())
            let key = SymmetricKey(size: .bits256), keyID = UUID()
            let version = SyncRecordVersion(profileID: UUID(), revisionID: UUID())
            let original = try SyncRecordCipher.seal(document: Data("synthetic transport document".utf8), version: version,
                spaceID: scope.spaceID, keyID: keyID, key: key)
            let storeRoot = root.appendingPathComponent("store"), assets = root.appendingPathComponent("assets")
            let store = try SyncOutboxStore(root: storeRoot, scope: scope), gate = CloudSyncEventGate(store: store)
            try await store.enqueue(original)
            let prepared = try CloudRecordCodec.prepare(original, directory: assets)
            try await gate.receive(prepared.record)
            let reopened = try SyncOutboxStore(root: storeRoot, scope: scope)
            guard let candidate = try await reopened.candidates().first,
                  candidate.received.encrypted == original,
                  try SyncRecordCipher.open(candidate.received.encrypted, spaceID: scope.spaceID, keyID: keyID, key: key) == Data("synthetic transport document".utf8) else { return "CloudKit 资产候选重开失败" }
            let deletedVersion = SyncRecordVersion(profileID: version.profileID, revisionID: UUID())
            let deleted = try SyncRecordCipher.seal(document: nil, version: deletedVersion, spaceID: scope.spaceID, keyID: keyID, key: key)
            try await store.enqueue(deleted)
            try await gate.uploaded(prepared.record)
            guard try await store.pendingRecords() == [deleted],
                  try await store.uploadReceipts().first?.version == version else { return "CloudKit 旧回执保护失败" }
            let remote = try SyncRecordCipher.seal(document: nil, version: deletedVersion, spaceID: scope.spaceID, keyID: keyID, key: key)
            let remoteAsset = try CloudRecordCodec.prepare(remote, directory: assets)
            guard try await gate.resolveSaveConflict(remoteAsset.record, sent: deleted) == .blocked else { return "不同密文被错误确认" }
            let final = try SyncOutboxStore(root: storeRoot, scope: scope)
            guard try await final.candidates().count == 2,
                  try await final.blockedVersions() == [deletedVersion],
                  try await final.pendingRecords() == [deleted],
                  try await final.uploadReceipts().count == 1 else { return "CloudKit 冲突恢复失败" }
            // 不同密文的历史证据不能被曾经收到过的本机版本盖掉。
            let deletedAsset = try CloudRecordCodec.prepare(deleted, directory: assets)
            try await gate.receive(deletedAsset.record)
            guard try await store.recoverIdenticalBlockedUploads() == 0 else { return "真实碰撞被历史候选错误解除" }
            let replayVersion = SyncRecordVersion(profileID: UUID(), revisionID: UUID())
            let replayed = try SyncRecordCipher.seal(document: nil, version: replayVersion, spaceID: scope.spaceID, keyID: keyID, key: key)
            let replay = try CloudRecordCodec.prepare(replayed, directory: assets)
            try await store.enqueue(replayed)
            try await gate.conflict(replay.record, localVersion: replayVersion)
            let repaired = try SyncOutboxStore(root: storeRoot, scope: scope)
            guard try await repaired.recoverIdenticalBlockedUploads() == 1,
                  try await repaired.pendingRecords() == [deleted],
                  try await repaired.blockedVersions() == [deletedVersion],
                  try await repaired.candidates().count == 4,
                  try await repaired.uploadReceipts().count == 2,
                  try await CloudSyncEventGate(store: repaired).resolveSaveConflict(replay.record, sent: replayed) == .uploaded,
                  try await repaired.uploadReceipts().count == 2 else { return "相同密文重放或旧阻塞恢复失败" }
            return "SDK 资产、候选重开、回执、冲突保留及重放恢复通过"
        } catch { return "CloudKit 本地传输探针失败（\(String(reflecting: type(of: error)))）" }
    }
}
