import CryptoKit
import Darwin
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
    #if os(macOS)
    public static let maximumSize = 64 * 1024 * 1024
    #else
    public static let maximumSize = 32 * 1024 * 1024
    #endif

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
        return try configuration(fromPointer: pointer, in: container)
    }

    /// 供系统设置等无参数恢复场景读取已确认可用的快照；缺失时回退 active 指针。
    public static func lastKnownGoodConfiguration(in container: URL) throws -> SnapshotConfiguration {
        let good = container.appendingPathComponent("last-known-good-snapshot.json")
        if FileManager.default.fileExists(atPath: good.path) {
            return try configuration(fromPointer: good, in: container)
        }
        return try activeConfiguration(in: container)
    }

    /// 供扩展按宿主显式传入的受控 revisionID 读取候选快照，不接受任意路径。
    public static func configuration(for revisionID: UUID, in container: URL) throws -> SnapshotConfiguration {
        let read = try readRevision(revisionID, in: container, includeResources: false)
        let snapshot = read.snapshot
        let allowed = RuntimeResourceStager.requiredFilenames(in: snapshot.yaml)
        return SnapshotConfiguration(
            profileID: snapshot.profileID,
            revisionID: snapshot.revisionID,
            yaml: snapshot.yaml,
            sourceRevisionID: snapshot.sourceRevisionID,
            runtimeResources: read.locations.filter { allowed.contains($0.filename) }
        )
    }

    private static func configuration(fromPointer pointer: URL, in container: URL) throws -> SnapshotConfiguration {
        let read = try readPointer(pointer, in: container, includeResources: false)
        let snapshot = read.snapshot
        let allowed = RuntimeResourceStager.requiredFilenames(in: snapshot.yaml)
        return SnapshotConfiguration(
            profileID: snapshot.profileID,
            revisionID: snapshot.revisionID,
            yaml: snapshot.yaml,
            sourceRevisionID: snapshot.sourceRevisionID,
            runtimeResources: read.locations.filter { allowed.contains($0.filename) }
        )
    }

    public static func revision(_ id: UUID, in container: URL) throws -> RuntimeSnapshot {
        try readRevision(id, in: container, includeResources: true).snapshot
    }

    fileprivate static func readRevision(_ id: UUID, in container: URL, includeResources: Bool) throws -> ReadSnapshot {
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

    fileprivate static func readPointerID(_ url: URL) -> UUID? {
        guard FileManager.default.fileExists(atPath: url.path),
              let data = try? limitedRead(url, maximum: 4096),
              let pointer = try? JSONDecoder().decode(SnapshotPointer.self, from: data),
              pointer.schemaVersion == 1 else { return nil }
        return pointer.revisionID
    }

    static func snapshotDirectory(_ id: UUID, in container: URL) -> URL {
        container.appendingPathComponent("runtime-snapshots", isDirectory: true)
            .appendingPathComponent(id.uuidString, isDirectory: true)
    }

    static func digest(_ content: Data) -> String {
        SHA256.hash(data: content).map { String(format: "%02x", $0) }.joined()
    }

    fileprivate static func verifyResource(_ url: URL, manifest: SnapshotResourceManifest) throws {
        // 使用 POSIX 流式读取与复用 64 KiB 缓冲校验 SHA-256，避免 FileHandle.read(upToCount:)
        // 在 Swift Concurrency 协作线程中堆积大量未排空的 ObjC autoreleased NSData（曾导致 24+ MiB 泄漏）。
        let descriptor = url.path.withCString { Darwin.open($0, O_RDONLY | O_NOFOLLOW) }
        guard descriptor >= 0 else {
            if errno == ELOOP { throw SnapshotError.invalidManifest }
            throw SnapshotError.invalidManifest
        }
        defer { Darwin.close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0,
              (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG) else {
            throw SnapshotError.invalidManifest
        }
        guard info.st_size == off_t(manifest.byteCount) else {
            throw SnapshotError.contentMismatch
        }
        var hash = SHA256()
        var buffer = [UInt8](repeating: 0, count: 65536)
        var total = 0
        while true {
            let bytesRead = buffer.withUnsafeMutableBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                while true {
                    let result = Darwin.read(descriptor, base, raw.count)
                    if result < 0 && errno == EINTR { continue }
                    return result
                }
            }
            if bytesRead < 0 { throw SnapshotError.contentMismatch }
            if bytesRead == 0 { break }
            guard bytesRead <= manifest.byteCount - total else { throw SnapshotError.contentMismatch }
            buffer.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                hash.update(bufferPointer: UnsafeRawBufferPointer(start: base, count: bytesRead))
            }
            total += bytesRead
        }
        let digest = hash.finalize().map { String(format: "%02x", $0) }.joined()
        guard total == manifest.byteCount, digest == manifest.digest else { throw SnapshotError.contentMismatch }
    }

    private static func limitedRead(_ url: URL, maximum: Int) throws -> Data {
        let descriptor = url.path.withCString { Darwin.open($0, O_RDONLY | O_NOFOLLOW) }
        guard descriptor >= 0 else {
            if errno == ELOOP { throw SnapshotError.invalidManifest }
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        defer { Darwin.close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0,
              (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG) else {
            throw SnapshotError.invalidManifest
        }
        guard info.st_size >= 0, info.st_size <= off_t(maximum) else {
            throw SnapshotError.oversizedContent
        }
        let expected = Int(info.st_size)
        if expected == 0 { return Data() }
        var content = Data()
        content.reserveCapacity(expected)
        var buffer = [UInt8](repeating: 0, count: min(65536, expected))
        while true {
            let bytesRead = buffer.withUnsafeMutableBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                while true {
                    let result = Darwin.read(descriptor, base, raw.count)
                    if result < 0 && errno == EINTR { continue }
                    return result
                }
            }
            if bytesRead < 0 {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
            if bytesRead == 0 { break }
            guard bytesRead <= maximum - content.count else { throw SnapshotError.oversizedContent }
            buffer.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                content.append(base.assumingMemoryBound(to: UInt8.self), count: bytesRead)
            }
        }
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
            let existing = try SnapshotReader.readRevision(snapshot.revisionID, in: container, includeResources: false)
            let existingManifests = existing.locations.map {
                SnapshotResourceManifest(filename: $0.filename, byteCount: $0.byteCount, digest: $0.digest)
            }
            guard existing.snapshot.profileID == snapshot.profileID,
                  existing.snapshot.sourceRevisionID == snapshot.sourceRevisionID,
                  existing.snapshot.yaml == snapshot.yaml,
                  existingManifests == resources else {
                throw SnapshotError.revisionCollision
            }
            return
        }
        try writeSnapshotDirectory(directory: directory, profileID: snapshot.profileID, revisionID: snapshot.revisionID,
                                   sourceRevisionID: snapshot.sourceRevisionID, yaml: snapshot.yaml, manifests: resources) { resourceDir in
            for resource in snapshot.resources {
                try protectedWrite(resource.content, to: resourceDir.appendingPathComponent(resource.filename))
            }
        }
    }

    /// 复用已校验的不可变文件位置发布候选快照；同一版本目录已存在且摘要一致时零复制直接返回。
    public func saveCandidateFromLocations(
        profileID: UUID,
        revisionID: UUID,
        sourceRevisionID: UUID,
        yaml: Data,
        resourceLocations: [SnapshotResourceLocation]
    ) throws {
        guard !yaml.isEmpty, yaml.count <= SnapshotReader.maximumSize else {
            throw SnapshotError.oversizedContent
        }
        let sorted = resourceLocations.sorted { $0.filename < $1.filename }
        let manifests = sorted.map { SnapshotResourceManifest(filename: $0.filename, byteCount: $0.byteCount, digest: $0.digest) }
        try SnapshotResources.validate(manifests)
        try fileManager.createDirectory(
            at: container, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
        )
        let directory = SnapshotReader.snapshotDirectory(revisionID, in: container)
        if fileManager.fileExists(atPath: directory.path) {
            let existing = try SnapshotReader.readRevision(revisionID, in: container, includeResources: false)
            let existingManifests = existing.locations.map {
                SnapshotResourceManifest(filename: $0.filename, byteCount: $0.byteCount, digest: $0.digest)
            }
            guard existing.snapshot.profileID == profileID,
                  existing.snapshot.sourceRevisionID == sourceRevisionID,
                  existing.snapshot.yaml == yaml,
                  existingManifests == manifests else {
                throw SnapshotError.revisionCollision
            }
            return
        }
        try writeSnapshotDirectory(directory: directory, profileID: profileID, revisionID: revisionID,
                                   sourceRevisionID: sourceRevisionID, yaml: yaml, manifests: manifests) { resourceDir in
            for (location, manifest) in zip(sorted, manifests) {
                try SnapshotReader.verifyResource(location.source, manifest: manifest)
                let destination = resourceDir.appendingPathComponent(location.filename)
                do {
                    try fileManager.linkItem(at: location.source, to: destination)
                } catch {
                    try fileManager.copyItem(at: location.source, to: destination)
                }
                try fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destination.path)
            }
        }
    }

    private func writeSnapshotDirectory(
        directory: URL,
        profileID: UUID,
        revisionID: UUID,
        sourceRevisionID: UUID?,
        yaml: Data,
        manifests: [SnapshotResourceManifest],
        populateResources: (URL) throws -> Void
    ) throws {
        let parent = directory.deletingLastPathComponent()
        try fileManager.createDirectory(at: parent, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let staging = parent.appendingPathComponent(".staging-" + UUID().uuidString, isDirectory: true)
        try fileManager.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fileManager.removeItem(at: staging) }
        let manifest = SnapshotManifest(
            schemaVersion: sourceRevisionID == nil ? 2 : 3,
            profileID: profileID,
            revisionID: revisionID,
            byteCount: yaml.count,
            digest: SnapshotReader.digest(yaml),
            resources: manifests,
            sourceRevisionID: sourceRevisionID
        )
        if !manifests.isEmpty {
            let resourceDirectory = staging.appendingPathComponent("resources", isDirectory: true)
            try fileManager.createDirectory(at: resourceDirectory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            try populateResources(resourceDirectory)
        }
        try protectedWrite(yaml, to: staging.appendingPathComponent("config.yaml"))
        try protectedWrite(try JSONEncoder().encode(manifest), to: staging.appendingPathComponent("manifest.json"))
        // 同一文件系统内重命名后，读取者才可能看到完整目录。
        try fileManager.moveItem(at: staging, to: directory)
    }

    public func setCandidatePointer(_ revisionID: UUID) throws {
        _ = try SnapshotReader.readRevision(revisionID, in: container, includeResources: false)
        let encoded = try JSONEncoder().encode(SnapshotPointer(schemaVersion: 1, revisionID: revisionID))
        try protectedWrite(encoded, to: container.appendingPathComponent("candidate-snapshot.json"))
    }

    public func clearCandidatePointer(ifMatches revisionID: UUID) {
        let url = container.appendingPathComponent("candidate-snapshot.json")
        if SnapshotReader.readPointerID(url) == revisionID {
            try? fileManager.removeItem(at: url)
        }
    }

    /// 仅在会话与系统接入均已确认一致后更新“上次确认可用”指针。
    public func markConfirmedGood(_ revisionID: UUID) throws {
        _ = try SnapshotReader.readRevision(revisionID, in: container, includeResources: false)
        let encoded = try JSONEncoder().encode(SnapshotPointer(schemaVersion: 1, revisionID: revisionID))
        try protectedWrite(encoded, to: container.appendingPathComponent("last-known-good-snapshot.json"))
        clearCandidatePointer(ifMatches: revisionID)
    }

    public func activate(_ revisionID: UUID) throws {
        _ = try SnapshotReader.readRevision(revisionID, in: container, includeResources: false)
        let pointer = container.appendingPathComponent("active-snapshot.json")
        if let current = try? SnapshotReader.activeConfiguration(in: container) {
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
        guard let activeID = SnapshotReader.readPointerID(container.appendingPathComponent("active-snapshot.json")),
              activeID == expected else { return nil }
        return try rollback()
    }

    public func active() throws -> RuntimeSnapshot {
        try SnapshotReader.active(in: container)
    }

    /// 回收无指针引用的孤儿快照目录和中断遗留的暂存目录，防止磁盘持续增长。
    @discardableResult
    public func prune(retaining pinned: Set<UUID> = []) throws -> Int {
        let parent = container.appendingPathComponent("runtime-snapshots", isDirectory: true)
        guard fileManager.fileExists(atPath: parent.path) else { return 0 }
        var kept = pinned
        for name in ["active-snapshot.json", "previous-snapshot.json", "last-known-good-snapshot.json", "candidate-snapshot.json"] {
            if let id = SnapshotReader.readPointerID(container.appendingPathComponent(name)) {
                kept.insert(id)
            }
        }
        var removed = 0
        for item in try fileManager.contentsOfDirectory(at: parent, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey]) {
            let name = item.lastPathComponent
            if name.hasPrefix(".staging-") {
                try? fileManager.removeItem(at: item)
                removed += 1
                continue
            }
            guard let id = UUID(uuidString: name), !kept.contains(id) else { continue }
            try fileManager.removeItem(at: item)
            removed += 1
        }
        return removed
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
