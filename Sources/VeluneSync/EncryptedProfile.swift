import CryptoKit
import Foundation

public struct ProfileRevision: Codable, Equatable, Sendable {
    public let profileID: UUID
    public let revisionID: UUID
    public let parentRevisionID: UUID?
    public let yaml: Data

    public init(profileID: UUID, revisionID: UUID = UUID(), parentRevisionID: UUID? = nil, yaml: Data) {
        self.profileID = profileID
        self.revisionID = revisionID
        self.parentRevisionID = parentRevisionID
        self.yaml = yaml
    }
}

public enum SyncPayloadError: Error {
    case unsupportedSchema
    case wrongKey
    case oversizedPayload
    case invalidEnvelope
}

public struct EncryptedProfile: Codable, Sendable {
    public let schemaVersion: Int
    public let keyID: UUID
    public let profileID: UUID
    public let revisionID: UUID
    public let sealedBytes: Data
}

public enum ProfileCipher {
    public static let maximumPayloadSize = 4 * 1024 * 1024

    private static func context(keyID: UUID, profileID: UUID, revisionID: UUID) -> Data {
        Data("velune.profile.v1|\(keyID)|\(profileID)|\(revisionID)".utf8)
    }

    public static func seal(_ revision: ProfileRevision, key: SymmetricKey, keyID: UUID) throws -> EncryptedProfile {
        guard revision.yaml.count <= maximumPayloadSize else { throw SyncPayloadError.oversizedPayload }
        let encoded = try JSONEncoder().encode(revision)
        let sealed = try AES.GCM.seal(encoded, using: key, authenticating: context(
            keyID: keyID, profileID: revision.profileID, revisionID: revision.revisionID
        ))
        guard let combined = sealed.combined else { throw SyncPayloadError.invalidEnvelope }
        return EncryptedProfile(schemaVersion: 1, keyID: keyID, profileID: revision.profileID,
                                revisionID: revision.revisionID, sealedBytes: combined)
    }

    public static func open(_ envelope: EncryptedProfile, key: SymmetricKey, keyID: UUID) throws -> ProfileRevision {
        guard envelope.schemaVersion == 1 else { throw SyncPayloadError.unsupportedSchema }
        guard envelope.keyID == keyID else { throw SyncPayloadError.wrongKey }
        // JSON 的 Base64 编码会放大原始 YAML，限制在解密与反序列化前生效。
        guard envelope.sealedBytes.count <= maximumPayloadSize * 2 else { throw SyncPayloadError.oversizedPayload }
        let sealed = try AES.GCM.SealedBox(combined: envelope.sealedBytes)
        let plaintext = try AES.GCM.open(sealed, using: key, authenticating: context(
            keyID: envelope.keyID, profileID: envelope.profileID, revisionID: envelope.revisionID
        ))
        let revision = try JSONDecoder().decode(ProfileRevision.self, from: plaintext)
        guard revision.profileID == envelope.profileID, revision.revisionID == envelope.revisionID else {
            throw SyncPayloadError.invalidEnvelope
        }
        guard revision.yaml.count <= maximumPayloadSize else { throw SyncPayloadError.oversizedPayload }
        return revision
    }
}
