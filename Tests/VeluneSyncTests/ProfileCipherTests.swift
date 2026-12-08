import CryptoKit
import Foundation
import Testing
@testable import VeluneSync

struct ProfileCipherTests {
    let key = SymmetricKey(size: .bits256)
    let keyID = UUID()

    @Test func roundTripAndRandomNonce() throws {
        let revision = ProfileRevision(profileID: UUID(), yaml: Data("rules: [MATCH,DIRECT]".utf8))
        let first = try ProfileCipher.seal(revision, key: key, keyID: keyID)
        let second = try ProfileCipher.seal(revision, key: key, keyID: keyID)
        #expect(first.sealedBytes != second.sealedBytes)
        #expect(try ProfileCipher.open(first, key: key, keyID: keyID) == revision)
    }

    @Test func modifiedCiphertextRejected() throws {
        let original = try ProfileCipher.seal(ProfileRevision(profileID: UUID(), yaml: Data("secret".utf8)), key: key, keyID: keyID)
        var bytes = original.sealedBytes
        bytes[bytes.startIndex] ^= 1
        let damaged = EncryptedProfile(schemaVersion: 1, keyID: keyID, profileID: original.profileID,
                                       revisionID: original.revisionID, sealedBytes: bytes)
        #expect(throws: (any Error).self) { try ProfileCipher.open(damaged, key: key, keyID: keyID) }
    }

    @Test func swappedRecordAndWrongKeyRejected() throws {
        let original = try ProfileCipher.seal(ProfileRevision(profileID: UUID(), yaml: Data()), key: key, keyID: keyID)
        let swapped = EncryptedProfile(schemaVersion: 1, keyID: keyID, profileID: UUID(),
                                       revisionID: original.revisionID, sealedBytes: original.sealedBytes)
        #expect(throws: (any Error).self) { try ProfileCipher.open(swapped, key: key, keyID: keyID) }
        #expect(throws: (any Error).self) {
            try ProfileCipher.open(original, key: SymmetricKey(size: .bits256), keyID: keyID)
        }
        #expect(throws: SyncPayloadError.wrongKey) { try ProfileCipher.open(original, key: key, keyID: UUID()) }
    }

    @Test func unknownSchemaRejected() throws {
        let envelope = EncryptedProfile(schemaVersion: 2, keyID: keyID, profileID: UUID(), revisionID: UUID(), sealedBytes: Data())
        #expect(throws: SyncPayloadError.unsupportedSchema) { try ProfileCipher.open(envelope, key: key, keyID: keyID) }
    }

    @Test func oversizedPlaintextRejected() throws {
        let revision = ProfileRevision(profileID: UUID(), yaml: Data(repeating: 0, count: ProfileCipher.maximumPayloadSize + 1))
        #expect(throws: SyncPayloadError.oversizedPayload) { try ProfileCipher.seal(revision, key: key, keyID: keyID) }
    }

    @Test func divergentChangesPreserved() {
        let profileID = UUID()
        let root = ProfileRevision(profileID: profileID, yaml: Data())
        let local = ProfileRevision(profileID: profileID, parentRevisionID: root.revisionID, yaml: Data("local".utf8))
        let remote = ProfileRevision(profileID: profileID, parentRevisionID: root.revisionID, yaml: Data("remote".utf8))
        #expect(RevisionDecision.compare(local: local, remote: remote) == .preserveBoth)
        #expect(RevisionDecision.compare(local: root, remote: local) == .acceptRemote)
        #expect(RevisionDecision.compare(local: local, remote: root) == .keepLocal)
        #expect(RevisionDecision.compare(local: local, remote: local) == .unchanged)
    }

    @Test func unrelatedAndInconsistentVersionsPreserved() {
        let id = UUID(), version = UUID()
        let local = ProfileRevision(profileID: id, revisionID: version, yaml: Data("one".utf8))
        let damaged = ProfileRevision(profileID: id, revisionID: version, yaml: Data("two".utf8))
        #expect(RevisionDecision.compare(local: local, remote: damaged) == .preserveBoth)
        #expect(RevisionDecision.compare(local: local, remote: ProfileRevision(profileID: UUID(), yaml: Data())) == .differentProfiles)
    }
}
