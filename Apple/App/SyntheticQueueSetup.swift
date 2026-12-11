#if DEBUG && targetEnvironment(simulator)
import CloudKit
import CryptoKit
import Foundation

// 仅隔离模拟器目录中建立合成记录；密钥不保存，重开后盘点仍不能依赖解密。
enum SyntheticQueueSetup {
    static var enabled: Bool {
        ProcessInfo.processInfo.environment["VELUNE_UI_TEST_LOCAL_QUEUES"] == "1" &&
            UUID(uuidString: ProcessInfo.processInfo.environment["VELUNE_UI_TEST_ROOT"] ?? "") != nil
    }
    static func prepare(library: ProfileLibrary, root: URL) async throws {
        guard enabled else { return }
        let marker = root.deletingLastPathComponent().appendingPathComponent("local-queue-fixture.ready")
        guard !FileManager.default.fileExists(atPath: marker.path) else { return }
        let old = try opened("synthetic-history-owner"), current = try opened("synthetic-current-owner")
        let a = try await library.importLocal(name: "Queue fixture A", content: NodeUITestDriver.configuration)
        let b = try await library.importLocal(name: "Queue fixture B", content: NodeUITestDriver.configuration)
        try await library.enableSyncScope(old, enrolling: [a.id, b.id])
        guard let first = try await library.prepareSyncExport(for: a.id, opened: old),
              let second = try await library.prepareSyncExport(for: b.id, opened: old),
              let binding = try await library.activeSyncBinding() else { throw LibrarySyncError.invalidExport }
        let store = try SyncOutboxStore(root: root, scope: old.descriptor.scope)
        try await store.enqueue(first.encrypted); try await store.enqueue(second.encrypted)
        let incoming = try SyncRecordCipher.seal(document: Data("synthetic candidate".utf8), version: first.encrypted.version,
            spaceID: old.descriptor.spaceID, keyID: old.descriptor.keyID, key: old.key, clock: first.encrypted.clock)
        try await store.stageCandidate(received(incoming), blocking: first.encrypted.version)
        try await store.recordUpload(received(second.encrypted))
        try await library.rename(a.id, to: "Queue fixture later edit")
        try await library.disableSyncScope(expected: binding)
        try await library.enableSyncScope(current, enrolling: [])
        _ = try SyncOutboxStore(root: root, scope: current.descriptor.scope)
        if ProcessInfo.processInfo.environment["VELUNE_UI_TEST_QUEUE_UNREADABLE"] == "1" {
            let missing = root.appendingPathComponent(old.account.accountDigest).appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: missing, withIntermediateDirectories: true)
        }
        try Data([1]).write(to: marker, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: marker.path)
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
