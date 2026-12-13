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
    public let sourceRevisionID: UUID?
    public let resources: [SnapshotResource]

    public init(profileID: UUID, revisionID: UUID = UUID(), yaml: Data, resources: [SnapshotResource] = [], sourceRevisionID: UUID? = nil) {
        self.profileID = profileID
        self.revisionID = revisionID
        self.yaml = yaml
        self.sourceRevisionID = sourceRevisionID
        self.resources = resources.sorted { $0.filename < $1.filename }
    }
}

public struct SnapshotConfiguration: Sendable, Equatable {
    public let profileID: UUID
    public let revisionID: UUID
    public let yaml: Data
    public let sourceRevisionID: UUID?
    public let runtimeResources: [SnapshotResourceLocation]
    public init(profileID: UUID, revisionID: UUID, yaml: Data, sourceRevisionID: UUID? = nil,
                runtimeResources: [SnapshotResourceLocation] = []) {
        self.profileID = profileID; self.revisionID = revisionID; self.yaml = yaml
        self.sourceRevisionID = sourceRevisionID; self.runtimeResources = runtimeResources
    }
}

fileprivate struct ReadSnapshot {
    let snapshot: RuntimeSnapshot
    let locations: [SnapshotResourceLocation]
}
private struct SnapshotManifest: Codable {
    let schemaVersion: Int
    let profileID: UUID
    let revisionID: UUID
    let byteCount: Int
    let digest: String
    let resources: [SnapshotResourceManifest]?
    let sourceRevisionID: UUID?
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
        return try readPointer(pointer, in: container).snapshot
    }

    // 扩展验证全部资源而不同时载入原始字节；provider 已冻结，Geo 文件位置供流式暂存。
    public static func activeConfiguration(in container: URL) throws -> SnapshotConfiguration {
        let pointer = container.appendingPathComponent("active-snapshot.json")
        guard FileManager.default.fileExists(atPath: pointer.path) else { throw SnapshotError.missingActiveSnapshot }
        let read = try readPointer(pointer, in: container, includeResources: false)
        let snapshot = read.snapshot
        return SnapshotConfiguration(profileID: snapshot.profileID, revisionID: snapshot.revisionID, yaml: snapshot.yaml,
            sourceRevisionID: snapshot.sourceRevisionID, runtimeResources: read.locations.filter { RuntimeResourceStager.geodataFilenames.contains($0.filename) })
    }

    public static func revision(_ id: UUID, in container: URL) throws -> RuntimeSnapshot {
        try readRevision(id, in: container, includeResources: true).snapshot
    }

    private static func readRevision(_ id: UUID, in container: URL, includeResources: Bool) throws -> ReadSnapshot {
        let directory = snapshotDirectory(id, in: container)
        let manifest: SnapshotManifest
        do {
            manifest = try JSONDecoder().decode(
                SnapshotManifest.self, from: limitedRead(directory.appendingPathComponent("manifest.json"), maximum: 65536)
            )
        } catch {
            throw SnapshotError.invalidManifest
        }
        guard [1, 2, 3].contains(manifest.schemaVersion), manifest.revisionID == id,
              (manifest.schemaVersion == 1 ? manifest.resources == nil : manifest.resources != nil),
              (manifest.schemaVersion == 3 ? manifest.sourceRevisionID != nil : manifest.sourceRevisionID == nil),
              manifest.byteCount > 0, manifest.byteCount <= maximumSize else {
            throw SnapshotError.invalidManifest
        }
        let content = try limitedRead(directory.appendingPathComponent("config.yaml"), maximum: maximumSize)
        guard content.count == manifest.byteCount, digest(content) == manifest.digest else {
            throw SnapshotError.contentMismatch
        }
        let entries = manifest.resources ?? []
        try SnapshotResources.validate(entries)
        var resources: [SnapshotResource] = []
        var locations: [SnapshotResourceLocation] = []
        if !entries.isEmpty {
            let resourceDirectory = directory.appendingPathComponent("resources", isDirectory: true)
            let values = try resourceDirectory.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard values.isDirectory == true, values.isSymbolicLink != true else { throw SnapshotError.invalidManifest }
            for entry in entries {
                let file = resourceDirectory.appendingPathComponent(entry.filename)
                if includeResources {
                    let content = try limitedRead(file, maximum: entry.byteCount)
                    guard content.count == entry.byteCount, digest(content) == entry.digest else { throw SnapshotError.contentMismatch }
                    resources.append(SnapshotResource(filename: entry.filename, content: content))
                } else {
                    try verifyResource(file, manifest: entry)
                }
                locations.append(SnapshotResourceLocation(filename: entry.filename, source: file, byteCount: entry.byteCount, digest: entry.digest))
            }
        }
        return ReadSnapshot(snapshot: RuntimeSnapshot(profileID: manifest.profileID, revisionID: id, yaml: content,
            resources: resources, sourceRevisionID: manifest.sourceRevisionID), locations: locations)
    }

    fileprivate static func readPointer(_ url: URL, in container: URL, includeResources: Bool = true) throws -> ReadSnapshot {
        let pointer: SnapshotPointer
        do {
            pointer = try JSONDecoder().decode(
                SnapshotPointer.self, from: limitedRead(url, maximum: 4096)
            )
        } catch {
            throw SnapshotError.invalidManifest
        }
        guard pointer.schemaVersion == 1 else { throw SnapshotError.invalidManifest }
        return try readRevision(pointer.revisionID, in: container, includeResources: includeResources)
    }

    static func snapshotDirectory(_ id: UUID, in container: URL) -> URL {
        container.appendingPathComponent("runtime-snapshots", isDirectory: true)
            .appendingPathComponent(id.uuidString, isDirectory: true)
    }

    static func digest(_ content: Data) -> String {
        SHA256.hash(data: content).map { String(format: "%02x", $0) }.joined()
    }

    private static func verifyResource(_ url: URL, manifest: SnapshotResourceManifest) throws {
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true else { throw SnapshotError.invalidManifest }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        var hash = SHA256()
        var count = 0
        while let block = try file.read(upToCount: 65536), !block.isEmpty {
            guard block.count <= manifest.byteCount - count else { throw SnapshotError.contentMismatch }
            count += block.count
            hash.update(data: block)
        }
        let digest = hash.finalize().map { String(format: "%02x", $0) }.joined()
        guard count == manifest.byteCount, digest == manifest.digest else { throw SnapshotError.contentMismatch }
    }

    private static func limitedRead(_ url: URL, maximum: Int) throws -> Data {
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true else { throw SnapshotError.invalidManifest }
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
        let resources = try SnapshotResources.manifests(for: snapshot.resources)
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
            schemaVersion: snapshot.sourceRevisionID == nil ? 2 : 3, profileID: snapshot.profileID, revisionID: snapshot.revisionID,
            byteCount: snapshot.yaml.count, digest: SnapshotReader.digest(snapshot.yaml), resources: resources,
            sourceRevisionID: snapshot.sourceRevisionID
        )
        if !snapshot.resources.isEmpty {
            let resourceDirectory = staging.appendingPathComponent("resources", isDirectory: true)
            try fileManager.createDirectory(at: resourceDirectory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            for resource in snapshot.resources {
                try protectedWrite(resource.content, to: resourceDirectory.appendingPathComponent(resource.filename))
            }
        }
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
        let previous = try SnapshotReader.readPointer(pointer, in: container).snapshot
        let encoded = try JSONEncoder().encode(SnapshotPointer(schemaVersion: 1, revisionID: previous.revisionID))
        try protectedWrite(encoded, to: container.appendingPathComponent("active-snapshot.json"))
        return previous
    }

    public func rollback(ifActiveRevisionID expected: UUID) throws -> RuntimeSnapshot? {
        guard try SnapshotReader.active(in: container).revisionID == expected else { return nil }
        return try rollback()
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
