#if VELUNE_CLOUDKIT_PROBE
import CloudKit
import CryptoKit
import Foundation
import Security

enum CloudProbeError: Error {
    case keychain(OSStatus)
    case keyMissing
    case invalidRecord
    case mismatchedPayload
}

// 仅同步合成测试数据，不读取用户订阅。此探针不等于正式同步引擎。
actor CloudProbe {
    private let database = CKContainer(identifier: "iCloud.dev.velune.prototype").privateCloudDatabase
    private let recordID = CKRecord.ID(recordName: "velune-probe-v1")
    private let service = "dev.velune.prototype.sync-key"

    func verifyRoundTrip() async throws -> String {
        let record: CKRecord
        do {
            record = try await database.record(for: recordID)
        } catch let error as CKError where error.code == .unknownItem {
            return try await createProbe()
        }
        guard let encoded = record["payload"] as? Data else { throw CloudProbeError.invalidRecord }
        let envelope = try JSONDecoder().decode(EncryptedProfile.self, from: encoded)
        // 远端已有数据但钥匙串尚未到达时，绝不生成新密钥覆盖。
        guard let keyBytes = try readKey() else { throw CloudProbeError.keyMissing }
        let restored = try ProfileCipher.open(envelope, key: SymmetricKey(data: keyBytes), keyID: envelope.keyID)
        guard restored.yaml == Data("velune synthetic sync probe v1".utf8) else {
            throw CloudProbeError.mismatchedPayload
        }
        return "云端合成配置已解密；请在另一台设备重复验证"
    }

    private func createProbe() async throws -> String {
        let keyBytes: Data
        if let existing = try readKey() {
            keyBytes = existing
        } else {
            keyBytes = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
            var query = keyQuery()
            query[kSecValueData as String] = keyBytes
            query[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
            let status = SecItemAdd(query as CFDictionary, nil)
            guard status == errSecSuccess else { throw CloudProbeError.keychain(status) }
        }
        let keyID = UUID()
        let revision = ProfileRevision(profileID: UUID(), yaml: Data("velune synthetic sync probe v1".utf8))
        let encrypted = try ProfileCipher.seal(revision, key: SymmetricKey(data: keyBytes), keyID: keyID)
        let record = CKRecord(recordType: "VeluneProbe", recordID: recordID)
        record["payload"] = try JSONEncoder().encode(encrypted) as CKRecordValue
        let result = try await database.modifyRecords(
            saving: [record], deleting: [], savePolicy: .ifServerRecordUnchanged, atomically: true
        )
        guard let save = result.saveResults[recordID] else { throw CloudProbeError.invalidRecord }
        _ = try save.get()
        return "合成测试记录已创建；请在另一台设备验证读取"
    }

    private func keyQuery() -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: "probe-v1",
            kSecAttrSynchronizable as String: true,
            kSecUseDataProtectionKeychain as String: true
        ]
    }

    private func readKey() throws -> Data? {
        var query = keyQuery()
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw CloudProbeError.keychain(status) }
        guard let key = result as? Data, key.count == 32 else { throw CloudProbeError.invalidRecord }
        return key
    }
}
#endif
