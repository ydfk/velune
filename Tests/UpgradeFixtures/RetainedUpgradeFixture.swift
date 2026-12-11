#if DEBUG && targetEnvironment(simulator)
import CloudKit
import CryptoKit
import Foundation

// 仅复制进历史源码构建目录：用该历史版本的模型和业务 API 写入隔离迁移夹具。
enum RetainedUpgradeFixture {
    static func prepare(library: ProfileLibrary, root: URL) async throws {
        let old = try opened("upgrade-history-owner"), current = try opened("upgrade-current-owner")
        let a = try await library.importLocal(name: "Upgrade original", content: NodeUITestDriver.configuration)
        let b = try await library.importLocal(name: "Upgrade deleted", content: NodeUITestDriver.configuration)
        _ = try await library.importLocal(name: "Upgrade local only", content: NodeUITestDriver.configuration)
        try await library.select(a.id)
        _ = try await library.updateNodeCollection(for: a.id, edit: .favorite(NodeFavorite(group: "Proxy", node: "DIRECT", kind: "Direct"), enabled: true))
        _ = try await library.updateNodeCollection(for: a.id, edit: .pin(PinnedNodeGroup(name: "Proxy", kind: "Selector"), enabled: true))
        try await library.enableSyncScope(old, enrolling: [a.id, b.id])
        guard let first = try await library.prepareSyncExport(for: a.id, opened: old),
              let second = try await library.prepareSyncExport(for: b.id, opened: old),
              let binding = try await library.activeSyncBinding() else { throw LibrarySyncError.invalidExport }
        let outbox = root.appendingPathComponent("sync")
        let store = try SyncOutboxStore(root: outbox, scope: old.descriptor.scope)
        try await store.enqueue(first.encrypted); try await store.enqueue(second.encrypted)
        let incoming = try SyncRecordCipher.seal(document: Data("synthetic migration candidate".utf8), version: first.encrypted.version,
            spaceID: old.descriptor.spaceID, keyID: old.descriptor.keyID, key: old.key, clock: first.encrypted.clock)
        try await store.stageCandidate(received(incoming), blocking: first.encrypted.version)
        try await store.recordUpload(received(second.encrypted))
        _ = try await store.checkpoint(serializationData: Data([1, 2, 3]), acknowledged: [])
        try await library.rename(a.id, to: "Upgrade later edit")
        _ = try await library.remove(b.id)
        try await library.disableSyncScope(expected: binding)
        try await library.enableSyncScope(current, enrolling: [])
        _ = try SyncOutboxStore(root: outbox, scope: current.descriptor.scope)
        // 最后写入就绪标记；不保存主密钥，当前版只读验收不能依赖解密或云端。
        let manifest = ["historicalSpace": old.descriptor.spaceID.uuidString, "currentSpace": current.descriptor.spaceID.uuidString]
        try JSONEncoder().encode(manifest).write(to: root.appendingPathComponent("upgrade-fixture-ready.json"), options: .atomic)
    }
    private static func opened(_ name: String) throws -> OpenedSyncSpace {
        let account = try SyncAccountIdentity(containerIdentifier: "iCloud.dev.velune.prototype", accountRecordName: name)
        let key = SymmetricKey(size: .bits256)
        return OpenedSyncSpace(account: account, descriptor: try SyncSpaceDescriptor.create(account: account, key: key), key: key)
    }
    private static func received(_ encrypted: EncryptedSyncRecord) throws -> ReceivedSyncRecord {
        let record = CKRecord(recordType: CloudRecordCodec.recordType, recordID: CloudRecordCodec.recordID(version: encrypted.version, spaceID: encrypted.spaceID))
        return ReceivedSyncRecord(encrypted: encrypted, systemFields: try CloudRecordCodec.encodeSystemFields(record))
    }
}
#endif
