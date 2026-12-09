import CryptoKit
import Foundation
#if SWIFT_PACKAGE
import VeluneSync
#endif

struct LibraryRemoteHead: Sendable {
    let version: SyncRecordVersion
    let fingerprint: String
    let clock: SyncCausalClock
    let document: LibrarySyncDocument?
    var tieKey: String { (document == nil ? "1" : "0") + version.revisionID.uuidString.lowercased() + fingerprint }

    static func decode(_ record: EncryptedSyncRecord, opened: OpenedSyncSpace) throws -> Self {
        guard record.schemaVersion == 2, let clock = record.clock else { throw LibrarySyncError.legacyCausalContext }
        let body = try SyncRecordCipher.open(record, spaceID: opened.descriptor.spaceID, keyID: opened.descriptor.keyID, key: opened.key)
        let document = try body.map { try JSONDecoder().decode(LibrarySyncDocument.self, from: $0) }
        try document?.validate(expectedProfileID: record.version.profileID)
        return Self(version: record.version, fingerprint: SyncRecordCipher.fingerprint(of: record), clock: clock, document: document)
    }

    func conflictCopyID(binding: LibrarySyncBinding) -> UUID {
        let material = "velune.conflict.v1|\(binding.accountStorageID)|\(binding.spaceID)|\(version.profileID)|\(version.revisionID)|\(fingerprint)"
        var bytes = Array(SHA256.hash(data: Data(material.utf8)).prefix(16))
        bytes[6] = (bytes[6] & 0x0f) | 0x80; bytes[8] = (bytes[8] & 0x3f) | 0x80
        return UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7], bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
    }
    func conflictDocument(binding: LibrarySyncBinding) throws -> LibrarySyncDocument {
        guard let document else { throw LibrarySyncError.invalidRemote }
        let id = conflictCopyID(binding: binding)
        return LibrarySyncDocument(schemaVersion: 1, profileID: id,
            name: String(document.name.prefix(95)) + " · 冲突 " + String(version.revisionID.uuidString.lowercased().prefix(8)),
            source: .local, sourceRevisionID: document.sourceRevisionID, yaml: document.yaml, subscriptionURL: nil,
            order: document.order, collection: document.collection.copied(to: id, revisionID: id))
    }
}

struct LibraryRemoteResolution {
    let winner: LibraryRemoteHead
    let copies: [LibraryRemoteHead]
    let observed: SyncCausalClock

    init(heads: [LibraryRemoteHead]) throws {
        guard !heads.isEmpty, let profileID = heads.first?.version.profileID,
              heads.allSatisfy({ $0.version.profileID == profileID }) else { throw LibrarySyncError.invalidRemote }
        var unique: [String: LibraryRemoteHead] = [:]
        for head in heads { unique[head.version.revisionID.uuidString + head.fingerprint] = head }
        let values = Array(unique.values)
        let frontier = values.filter { candidate in !values.contains { $0.clock.relation(to: candidate.clock) == .succeeds } }.sorted { $0.tieKey > $1.tieKey }
        guard let winner = frontier.first else { throw LibrarySyncError.invalidRemote }
        self.winner = winner
        var documents = winner.document.map { [$0] } ?? []
        var copies: [LibraryRemoteHead] = []
        for head in frontier.dropFirst() {
            guard let document = head.document, !documents.contains(where: { $0.sameUserContent(as: document) }) else { continue }
            copies.append(head); documents.append(document)
        }
        self.copies = copies
        observed = try values.reduce(SyncCausalClock()) { try $0.merging($1.clock) }
    }
}
