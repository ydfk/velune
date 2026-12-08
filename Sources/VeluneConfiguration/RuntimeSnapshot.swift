import CryptoKit
import Foundation

public enum SnapshotError: Error, Equatable {
    case missingActiveSnapshot
    case invalidManifest
    case contentMismatch
    case oversizedContent
    case revisionCollision
}

public struct RuntimeSnapshot: Sendable, Equatable {
    public let profileID: UUID
    public let revisionID: UUID
    public let yaml: Data

    public init(profileID: UUID, revisionID: UUID = UUID(), yaml: Data) {
        self.profileID = profileID
        self.revisionID = revisionID
        self.yaml = yaml
    }
}

private struct SnapshotManifest: Codable {
    let schemaVersion: Int
    let profileID: UUID
    let revisionID: UUID
    let byteCount: Int
    let digest: String
}

private struct SnapshotPointer: Codable {
    let schemaVersion: Int
    let revisionID: UUID
}

public enum SnapshotReader {
    public static let maximumSize = 4 * 1024 * 1024

    public static func active(in container: URL) throws -> RuntimeSnapshot {
        let pointer = container.appendingPathComponent("active-snapshot.json")
        guard FileManager.default.fileExists(atPath: pointer.path) else {
            throw SnapshotError.missingActiveSnapshot
        }
        return try readPointer(pointer, in: container)
    }

    public static func revision(_ id: UUID, in container: URL) throws -> RuntimeSnapshot {
        let directory = snapshotDirectory(id, in: container)
        let manifest: SnapshotManifest
        do {
            manifest = try JSONDecoder().decode(
                SnapshotManifest.self, from: limitedRead(directory.appendingPathComponent("manifest.json"), maximum: 4096)
            )
        } catch {
            throw SnapshotError.invalidManifest
        }
        guard manifest.schemaVersion == 1, manifest.revisionID == id,
              manifest.byteCount > 0, manifest.byteCount <= maximumSize else {
            throw SnapshotError.invalidManifest
        }
        let content = try limitedRead(directory.appendingPathComponent("config.yaml"), maximum: maximumSize)
        guard content.count == manifest.byteCount, digest(content) == manifest.digest else {
            throw SnapshotError.contentMismatch
        }
        return RuntimeSnapshot(profileID: manifest.profileID, revisionID: id, yaml: content)
    }

    fileprivate static func readPointer(_ url: URL, in container: URL) throws -> RuntimeSnapshot {
        let pointer: SnapshotPointer
        do {
            pointer = try JSONDecoder().decode(
                SnapshotPointer.self, from: limitedRead(url, maximum: 4096)
            )
        } catch {
            throw SnapshotError.invalidManifest
        }
        guard pointer.schemaVersion == 1 else { throw SnapshotError.invalidManifest }
        return try revision(pointer.revisionID, in: container)
    }

    fileprivate static func snapshotDirectory(_ id: UUID, in container: URL) -> URL {
        container.appendingPathComponent("runtime-snapshots", isDirectory: true)
            .appendingPathComponent(id.uuidString, isDirectory: true)
    }

    fileprivate static func digest(_ content: Data) -> String {
        SHA256.hash(data: content).map { String(format: "%02x", $0) }.joined()
    }

    private static func limitedRead(_ url: URL, maximum: Int) throws -> Data {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let content = try file.read(upToCount: maximum + 1) ?? Data()
        guard content.count <= maximum else { throw SnapshotError.oversizedContent }
        return content
    }
}

// 主 App 是唯一写入者；扩展只读取已提交的不可变目录。
// activate 不启动或重启 VPN，连接生命周期由上层控制。
public actor SnapshotStore {
    private let container: URL
    private let fileManager = FileManager.default

    public init(container: URL) {
        self.container = container
    }

    public func saveCandidate(_ snapshot: RuntimeSnapshot) throws {
        guard !snapshot.yaml.isEmpty, snapshot.yaml.count <= SnapshotReader.maximumSize else {
            throw SnapshotError.oversizedContent
        }
        try fileManager.createDirectory(
            at: container, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
        )
        let directory = SnapshotReader.snapshotDirectory(snapshot.revisionID, in: container)
        if fileManager.fileExists(atPath: directory.path) {
            guard try SnapshotReader.revision(snapshot.revisionID, in: container) == snapshot else {
                throw SnapshotError.revisionCollision
            }
            return
        }
        let parent = directory.deletingLastPathComponent()
        try fileManager.createDirectory(at: parent, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let staging = parent.appendingPathComponent(".staging-" + UUID().uuidString, isDirectory: true)
        try fileManager.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fileManager.removeItem(at: staging) }
        let manifest = SnapshotManifest(
            schemaVersion: 1, profileID: snapshot.profileID, revisionID: snapshot.revisionID,
            byteCount: snapshot.yaml.count, digest: SnapshotReader.digest(snapshot.yaml)
        )
        try protectedWrite(snapshot.yaml, to: staging.appendingPathComponent("config.yaml"))
        try protectedWrite(try JSONEncoder().encode(manifest), to: staging.appendingPathComponent("manifest.json"))
        // 同一文件系统内重命名后，读取者才可能看到完整目录。
        try fileManager.moveItem(at: staging, to: directory)
    }

    public func activate(_ revisionID: UUID) throws {
        _ = try SnapshotReader.revision(revisionID, in: container)
        let pointer = container.appendingPathComponent("active-snapshot.json")
        if let current = try? SnapshotReader.active(in: container) {
            if current.revisionID == revisionID { return }
            let previous = try Data(contentsOf: pointer)
            try protectedWrite(previous, to: container.appendingPathComponent("previous-snapshot.json"))
        }
        let encoded = try JSONEncoder().encode(SnapshotPointer(schemaVersion: 1, revisionID: revisionID))
        try protectedWrite(encoded, to: pointer)
    }

    public func rollback() throws -> RuntimeSnapshot {
        let pointer = container.appendingPathComponent("previous-snapshot.json")
        let previous = try SnapshotReader.readPointer(pointer, in: container)
        let encoded = try JSONEncoder().encode(SnapshotPointer(schemaVersion: 1, revisionID: previous.revisionID))
        try protectedWrite(encoded, to: container.appendingPathComponent("active-snapshot.json"))
        return previous
    }

    public func active() throws -> RuntimeSnapshot {
        try SnapshotReader.active(in: container)
    }

    private func protectedWrite(_ content: Data, to destination: URL) throws {
        #if os(iOS) || os(tvOS)
        try content.write(to: destination, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        #else
        try content.write(to: destination, options: .atomic)
        #endif
        try fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destination.path)
    }
}
