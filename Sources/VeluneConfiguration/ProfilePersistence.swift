import CryptoKit
import Foundation
import SwiftData

@Model
final class StoredProfile {
    @Attribute(.unique) var id: UUID
    var name: String
    var source: String
    var revisionID: UUID
    var updatedAt: Date
    var order: Int
    var digest: String
    var etag: String?
    var encodedUsage: Data?
    var sourceCredentialID: UUID?

    init(record: ProfileRecord, digest: String, etag: String?) throws {
        id = record.id
        name = record.name
        source = record.source.rawValue
        revisionID = record.revisionID
        updatedAt = record.updatedAt
        order = record.order
        self.digest = digest
        self.etag = etag
        encodedUsage = try record.usage.map { try JSONEncoder().encode($0) }
    }

    func record() throws -> ProfileRecord {
        guard let kind = ProfileSourceKind(rawValue: source) else { throw ProfileLibraryError.corruptStore }
        let usage = try encodedUsage.map { try JSONDecoder().decode(SubscriptionUsage.self, from: $0) }
        return ProfileRecord(id: id, name: name, source: kind, revisionID: revisionID, updatedAt: updatedAt, order: order, usage: usage)
    }
}

@Model
final class LibraryDeviceState {
    @Attribute(.unique) var key: String
    var selectedProfileID: UUID?
    var syncAccountStorageID: String?
    var syncAccountDigest: String?
    var syncSpaceID: UUID?
    init() { key = "device"; selectedProfileID = nil }
}

@Model
final class PendingProfileRemoval {
    @Attribute(.unique) var profileID: UUID
    var removeSecret: Bool
    var secretReferenceID: UUID?
    init(profileID: UUID, removeSecret: Bool, secretReferenceID: UUID? = nil) {
        self.profileID = profileID; self.removeSecret = removeSecret; self.secretReferenceID = secretReferenceID
    }
}

struct ProfileFiles {
    let root: URL

    func url(profile: UUID, revision: UUID) -> URL {
        root.appendingPathComponent("profile-content", isDirectory: true)
            .appendingPathComponent(profile.uuidString, isDirectory: true)
            .appendingPathComponent(revision.uuidString + ".yaml")
    }

    func write(_ content: Data, profile: UUID, revision: UUID) throws -> String {
        guard !content.isEmpty, content.count <= SnapshotReader.maximumSize else { throw ProfileLibraryError.invalidContent }
        let destination = url(profile: profile, revision: revision)
        try FileManager.default.createDirectory(
            at: destination.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
        )
        guard !FileManager.default.fileExists(atPath: destination.path) else { throw ProfileLibraryError.revisionConflict }
        #if os(iOS) || os(tvOS)
        try content.write(to: destination, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        #else
        try content.write(to: destination, options: .atomic)
        #endif
        do {
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destination.path)
        } catch {
            try? FileManager.default.removeItem(at: destination)
            throw error
        }
        return digest(content)
    }

    func read(profile: UUID, revision: UUID, expectedDigest: String) throws -> Data {
        let file = try FileHandle(forReadingFrom: url(profile: profile, revision: revision))
        defer { try? file.close() }
        let content = try file.read(upToCount: SnapshotReader.maximumSize + 1) ?? Data()
        guard !content.isEmpty, content.count <= SnapshotReader.maximumSize, digest(content) == expectedDigest else {
            throw ProfileLibraryError.corruptStore
        }
        return content
    }

    func remove(profile: UUID, revision: UUID) throws {
        try FileManager.default.removeItem(at: url(profile: profile, revision: revision))
    }

    func removeProfile(_ id: UUID) throws {
        let directory = root.appendingPathComponent("profile-content", isDirectory: true).appendingPathComponent(id.uuidString)
        if FileManager.default.fileExists(atPath: directory.path) {
            try FileManager.default.removeItem(at: directory)
        }
    }

    private func digest(_ content: Data) -> String {
        SHA256.hash(data: content).map { String(format: "%02x", $0) }.joined()
    }
}

@Model final class PendingCredentialCleanup {
    @Attribute(.unique) var referenceID: UUID
    init(referenceID: UUID) { self.referenceID = referenceID }
}
