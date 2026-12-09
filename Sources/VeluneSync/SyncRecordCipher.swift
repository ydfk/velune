import CryptoKit
import Foundation

public struct SyncSpace: Codable, Equatable, Sendable {
    public let accountDigest: String
    public let spaceID: UUID

    public init(accountRecordName: String, spaceID: UUID) {
        accountDigest = SHA256.hash(data: Data(accountRecordName.utf8)).map { String(format: "%02x", $0) }.joined()
        self.spaceID = spaceID
    }
    init(accountDigest: String, spaceID: UUID) { self.accountDigest = accountDigest; self.spaceID = spaceID }
    var isValid: Bool { accountDigest.utf8.count == 64 && accountDigest.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) } }
}

public struct SyncRecordVersion: Codable, Equatable, Sendable {
    public let profileID: UUID
    public let revisionID: UUID
    public init(profileID: UUID, revisionID: UUID) { self.profileID = profileID; self.revisionID = revisionID }
}

public struct EncryptedSyncRecord: Codable, Equatable, Sendable {
    public let schemaVersion: Int
    public let spaceID: UUID
    public let keyID: UUID
    public let version: SyncRecordVersion
    public let parentRevisionID: UUID?
    public let deleted: Bool
    public let sealedBytes: Data

    var isValid: Bool {
        schemaVersion == 1 && parentRevisionID != version.revisionID &&
            sealedBytes.count >= 28 && sealedBytes.count <= SyncRecordCipher.maximumDocumentBytes + 28
    }
}

public enum SyncRecordCipher {
    public static let maximumDocumentBytes = 8 * 1024 * 1024

    private static func context(spaceID: UUID, keyID: UUID, version: SyncRecordVersion,
                                parent: UUID?, deleted: Bool) -> Data {
        Data("velune.sync.v1|\(spaceID)|\(keyID)|\(version.profileID)|\(version.revisionID)|\(parent?.uuidString ?? "root")|\(deleted ? "deleted" : "document")".utf8)
    }

    public static func fingerprint(of record: EncryptedSyncRecord) -> String {
        var hash = SHA256()
        hash.update(data: context(spaceID: record.spaceID, keyID: record.keyID, version: record.version,
            parent: record.parentRevisionID, deleted: record.deleted))
        hash.update(data: record.sealedBytes)
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    // 整份文档一次加密，名称、排序、来源地址与收藏均不进入明文字段。
    public static func seal(document: Data?, version: SyncRecordVersion, parentRevisionID: UUID? = nil,
                            spaceID: UUID, keyID: UUID, key: SymmetricKey) throws -> EncryptedSyncRecord {
        guard key.bitCount == 256, parentRevisionID != version.revisionID else { throw SyncPayloadError.invalidEnvelope }
        let payload = document ?? Data()
        guard document == nil || !payload.isEmpty else { throw SyncPayloadError.invalidEnvelope }
        guard payload.count <= maximumDocumentBytes else { throw SyncPayloadError.oversizedPayload }
        let sealed = try AES.GCM.seal(payload, using: key, authenticating: context(spaceID: spaceID, keyID: keyID,
            version: version, parent: parentRevisionID, deleted: document == nil))
        guard let bytes = sealed.combined else { throw SyncPayloadError.invalidEnvelope }
        return EncryptedSyncRecord(schemaVersion: 1, spaceID: spaceID, keyID: keyID, version: version,
            parentRevisionID: parentRevisionID, deleted: document == nil, sealedBytes: bytes)
    }

    public static func open(_ record: EncryptedSyncRecord, spaceID: UUID, keyID: UUID, key: SymmetricKey) throws -> Data? {
        guard record.schemaVersion == 1 else { throw SyncPayloadError.unsupportedSchema }
        guard record.spaceID == spaceID, record.keyID == keyID, key.bitCount == 256 else { throw SyncPayloadError.wrongKey }
        guard record.isValid else { throw SyncPayloadError.invalidEnvelope }
        let box = try AES.GCM.SealedBox(combined: record.sealedBytes)
        let plaintext = try AES.GCM.open(box, using: key, authenticating: context(spaceID: record.spaceID,
            keyID: record.keyID, version: record.version, parent: record.parentRevisionID, deleted: record.deleted))
        guard plaintext.count <= maximumDocumentBytes,
              record.deleted ? plaintext.isEmpty : !plaintext.isEmpty else { throw SyncPayloadError.invalidEnvelope }
        return record.deleted ? nil : plaintext
    }
}
