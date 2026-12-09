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
    public let clock: SyncCausalClock?

    init(schemaVersion: Int, spaceID: UUID, keyID: UUID, version: SyncRecordVersion, parentRevisionID: UUID?, deleted: Bool, sealedBytes: Data, clock: SyncCausalClock? = nil) {
        self.schemaVersion = schemaVersion; self.spaceID = spaceID; self.keyID = keyID; self.version = version
        self.parentRevisionID = parentRevisionID; self.deleted = deleted; self.sealedBytes = sealedBytes; self.clock = clock
    }

    var isValid: Bool {
        [1, 2].contains(schemaVersion) && (schemaVersion == 1 ? clock == nil : (clock?.isValid == true && clock?.isEmpty == false)) && parentRevisionID != version.revisionID &&
            sealedBytes.count >= 28 && sealedBytes.count <= SyncRecordCipher.maximumDocumentBytes + 28
    }
}

public enum SyncRecordCipher {
    public static let maximumDocumentBytes = 8 * 1024 * 1024

    private static func context(spaceID: UUID, keyID: UUID, version: SyncRecordVersion,
                                parent: UUID?, deleted: Bool, schema: Int = 1, clock: SyncCausalClock? = nil) -> Data {
        var data = Data("velune.sync.v\(schema)|\(spaceID)|\(keyID)|\(version.profileID)|\(version.revisionID)|\(parent?.uuidString ?? "root")|\(deleted ? "deleted" : "document")".utf8)
        if let clock { data.append(Data("|clock:".utf8)); data.append(clock.authenticationBytes) }
        return data
    }

    public static func fingerprint(of record: EncryptedSyncRecord) -> String {
        var hash = SHA256()
        hash.update(data: context(spaceID: record.spaceID, keyID: record.keyID, version: record.version,
            parent: record.parentRevisionID, deleted: record.deleted, schema: record.schemaVersion, clock: record.clock))
        hash.update(data: record.sealedBytes)
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    // 整份文档一次加密，名称、排序、来源地址与收藏均不进入明文字段。
    public static func seal(document: Data?, version: SyncRecordVersion, parentRevisionID: UUID? = nil,
                            spaceID: UUID, keyID: UUID, key: SymmetricKey, clock: SyncCausalClock? = nil) throws -> EncryptedSyncRecord {
        guard key.bitCount == 256, parentRevisionID != version.revisionID else { throw SyncPayloadError.invalidEnvelope }
        guard clock == nil || (clock?.isValid == true && clock?.isEmpty == false) else { throw SyncClockError.invalidClock }
        let schema = clock == nil ? 1 : 2
        let payload = document ?? Data()
        guard document == nil || !payload.isEmpty else { throw SyncPayloadError.invalidEnvelope }
        guard payload.count <= maximumDocumentBytes else { throw SyncPayloadError.oversizedPayload }
        let sealed = try AES.GCM.seal(payload, using: key, authenticating: context(spaceID: spaceID, keyID: keyID,
            version: version, parent: parentRevisionID, deleted: document == nil, schema: schema, clock: clock))
        guard let bytes = sealed.combined else { throw SyncPayloadError.invalidEnvelope }
        return EncryptedSyncRecord(schemaVersion: schema, spaceID: spaceID, keyID: keyID, version: version,
            parentRevisionID: parentRevisionID, deleted: document == nil, sealedBytes: bytes, clock: clock)
    }

    public static func open(_ record: EncryptedSyncRecord, spaceID: UUID, keyID: UUID, key: SymmetricKey) throws -> Data? {
        guard [1, 2].contains(record.schemaVersion) else { throw SyncPayloadError.unsupportedSchema }
        guard record.spaceID == spaceID, record.keyID == keyID, key.bitCount == 256 else { throw SyncPayloadError.wrongKey }
        guard record.isValid else { throw SyncPayloadError.invalidEnvelope }
        let box = try AES.GCM.SealedBox(combined: record.sealedBytes)
        let plaintext = try AES.GCM.open(box, using: key, authenticating: context(spaceID: record.spaceID,
            keyID: record.keyID, version: record.version, parent: record.parentRevisionID, deleted: record.deleted, schema: record.schemaVersion, clock: record.clock))
        guard plaintext.count <= maximumDocumentBytes,
              record.deleted ? plaintext.isEmpty : !plaintext.isEmpty else { throw SyncPayloadError.invalidEnvelope }
        return record.deleted ? nil : plaintext
    }
}
