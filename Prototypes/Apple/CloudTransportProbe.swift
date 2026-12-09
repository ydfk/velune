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
            try await gate.conflict(remoteAsset.record, localVersion: deletedVersion)
            let final = try SyncOutboxStore(root: storeRoot, scope: scope)
            guard try await final.candidates().count == 2,
                  try await final.blockedVersions() == [deletedVersion],
                  try await final.pendingRecords() == [deleted],
                  try await final.uploadReceipts().count == 1 else { return "CloudKit 冲突恢复失败" }
            return "SDK 资产、候选重开、回执和冲突保留通过"
        } catch { return "CloudKit 本地传输探针失败（\(String(reflecting: type(of: error)))）" }
    }
}
