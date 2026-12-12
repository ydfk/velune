import Darwin
import Foundation

public enum LocalResourceAttachmentError: Error { case invalidContent, exceedsLimit, revisionConflict }

public struct LocalResourceAttachmentBinding: Codable, Equatable, Sendable {
    public let profileID: UUID
    public let sourceRevisionID: UUID
    public let sourceDigest: String

    public init(profileID: UUID, sourceRevisionID: UUID, source: Data) throws {
        guard !source.isEmpty, source.count <= SnapshotReader.maximumSize else { throw LocalResourceAttachmentError.invalidContent }
        self.profileID = profileID; self.sourceRevisionID = sourceRevisionID; sourceDigest = SnapshotReader.digest(source)
    }
    func validate() throws {
        guard sourceDigest.utf8.count == 64,
              sourceDigest.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
            throw LocalResourceAttachmentError.invalidContent
        }
    }
}

public struct LocalResourceAttachments: Sendable, Equatable {
    public let binding: LocalResourceAttachmentBinding
    public let revisionID: UUID
    public let resources: [SnapshotResource]
}

// 附件按本机资料版本保存，不保存用户路径、文件书签或下载认证元数据。
public actor LocalResourceAttachmentStore {
    private struct Entry: Codable {
        let schemaVersion: Int
        let binding: LocalResourceAttachmentBinding
        let revisionID: UUID
        let resources: [SnapshotResourceManifest]
        var bytes: Int { resources.reduce(0) { $0 + $1.byteCount } }
    }
    private let root: URL
    private let maximumBytes: Int
    private let maximumProfiles: Int
    public private(set) var cleanupPending = false

    public init(root: URL, maximumBytes: Int = 256 * 1024 * 1024, maximumProfiles: Int = 128) {
        self.root = root
        self.maximumBytes = min(max(maximumBytes, 1), 256 * 1024 * 1024)
        self.maximumProfiles = min(max(maximumProfiles, 1), 128)
    }

    // 仅核对有界元数据身份；冻结缓存已校验自己的资源副本，重新准备才读取输入附件字节。
    public func inspect(for binding: LocalResourceAttachmentBinding) throws -> LocalResourceAttachmentState {
        try binding.validate()
        let stored = try entry(for: binding.profileID)
        let matching = stored?.binding == binding ? stored : nil
        return LocalResourceAttachmentState(binding: binding, storedRevisionID: stored?.revisionID,
            matchingRevisionID: matching?.revisionID, files: matching?.resources.map {
                LocalResourceAttachmentFile(resourceID: $0.filename, byteCount: $0.byteCount, digest: $0.digest)
            } ?? [])
    }
    public func isCurrent(_ binding: LocalResourceAttachmentBinding, revisionID: UUID?) throws -> Bool {
        try inspect(for: binding).matchingRevisionID == revisionID
    }
    public func remove(binding: LocalResourceAttachmentBinding, expectedRevisionID: UUID) throws {
        try binding.validate()
        guard let stored = try entry(for: binding.profileID), stored.binding == binding,
              stored.revisionID == expectedRevisionID else { throw LocalResourceAttachmentError.revisionConflict }
        try Task.checkCancellation()
        try FileManager.default.removeItem(at: pointer(binding.profileID))
        try cleanup()
    }

    public func load(for binding: LocalResourceAttachmentBinding, excluding resourceIDs: Set<String> = []) throws -> LocalResourceAttachments? {
        try binding.validate()
        guard resourceIDs.count <= 64, resourceIDs.allSatisfy(SnapshotResources.accepts) else { throw LocalResourceAttachmentError.invalidContent }
        guard let entry = try entry(for: binding.profileID), entry.binding == binding else { return nil }
        let directory = object(entry.revisionID)
        try requireDirectory(root.appendingPathComponent("objects")); try requireDirectory(directory)
        var resources: [SnapshotResource] = []
        for resource in entry.resources where !resourceIDs.contains(resource.filename) {
            try Task.checkCancellation()
            let content = try read(directory.appendingPathComponent(resource.filename), maximum: resource.byteCount)
            guard content.count == resource.byteCount, SnapshotReader.digest(content) == resource.digest else {
                throw LocalResourceAttachmentError.invalidContent
            }
            resources.append(SnapshotResource(filename: resource.filename, content: content))
        }
        return LocalResourceAttachments(binding: binding, revisionID: entry.revisionID, resources: resources)
    }

    // 单一宿主 actor 写入；替换必须确认打开时的附件版本，旧选择不能覆盖新附件。
    @discardableResult
    public func save(_ resources: [SnapshotResource], for binding: LocalResourceAttachmentBinding,
                     replacing expectedRevisionID: UUID?) throws -> LocalResourceAttachments {
        try binding.validate(); try Task.checkCancellation()
        guard !resources.isEmpty else { throw LocalResourceAttachmentError.invalidContent }
        let manifests: [SnapshotResourceManifest]
        do { manifests = try SnapshotResources.manifests(for: resources) }
        catch { throw LocalResourceAttachmentError.invalidContent }
        let existing = try entries()
        let previous = existing.first { $0.binding.profileID == binding.profileID }
        let currentRevision = previous?.revisionID
        guard currentRevision == expectedRevisionID else { throw LocalResourceAttachmentError.revisionConflict }
        let id = UUID(), sorted = manifests.sorted { $0.filename < $1.filename }
        let candidate = Entry(schemaVersion: 1, binding: binding, revisionID: id, resources: sorted)
        let others = existing.filter { $0.binding.profileID != binding.profileID }
        guard others.count < maximumProfiles, candidate.bytes <= maximumBytes,
              others.reduce(0, { $0 + $1.bytes }) <= maximumBytes - candidate.bytes else {
            throw LocalResourceAttachmentError.exceedsLimit
        }
        try createDirectories()
        let directory = object(id)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        var published = false
        defer {
            if !published {
                do { try FileManager.default.removeItem(at: directory) } catch { cleanupPending = true }
            }
        }
        for resource in resources {
            try Task.checkCancellation()
            try write(resource.content, to: directory.appendingPathComponent(resource.filename))
        }
        try Task.checkCancellation()
        // 完整对象写好后才原子替换指针；中断不会暴露半份附件或提前删除旧版本。
        try publish(try JSONEncoder().encode(candidate), for: binding.profileID)
        published = true
        do { try cleanup() } catch { cleanupPending = true }
        return LocalResourceAttachments(binding: binding, revisionID: id, resources: resources.sorted { $0.filename < $1.filename })
    }

    public func remove(profileID: UUID) throws {
        if try entry(for: profileID) != nil { try FileManager.default.removeItem(at: pointer(profileID)) }
        try cleanup()
    }

    // 只在调用者明确提供当前绑定集合时淘汰已删除或源版本已变化的附件。
    public func prune(validBindings: [LocalResourceAttachmentBinding]) throws {
        guard Set(validBindings.map(\.profileID)).count == validBindings.count else { throw LocalResourceAttachmentError.invalidContent }
        for binding in validBindings { try binding.validate() }
        let valid = Dictionary(uniqueKeysWithValues: validBindings.map { ($0.profileID, $0) })
        for entry in try entries() where valid[entry.binding.profileID] != entry.binding {
            try FileManager.default.removeItem(at: pointer(entry.binding.profileID))
        }
        try cleanup()
    }

    public func cleanup() throws {
        cleanupPending = true
        let retained = Set(try entries().map(\.revisionID))
        let pointers = root.appendingPathComponent("pointers")
        if FileManager.default.fileExists(atPath: pointers.path) {
            for file in try FileManager.default.contentsOfDirectory(at: pointers, includingPropertiesForKeys: nil) {
                guard file.pathExtension == "pending", UUID(uuidString: file.deletingPathExtension().lastPathComponent) != nil else { continue }
                let values = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                guard values.isRegularFile == true, values.isSymbolicLink != true else { throw LocalResourceAttachmentError.invalidContent }
                try FileManager.default.removeItem(at: file)
            }
        }
        let objects = root.appendingPathComponent("objects")
        guard FileManager.default.fileExists(atPath: objects.path) else { cleanupPending = false; return }
        try requireDirectory(root); try requireDirectory(objects)
        for file in try FileManager.default.contentsOfDirectory(at: objects, includingPropertiesForKeys: nil) {
            guard let id = UUID(uuidString: file.lastPathComponent), !retained.contains(id) else { continue }
            try requireDirectory(file)
            try FileManager.default.removeItem(at: file)
        }
        cleanupPending = false
    }

    private func entry(for profileID: UUID) throws -> Entry? {
        let url = pointer(profileID)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        try requireDirectory(root); try requireDirectory(root.appendingPathComponent("pointers"))
        return try readEntry(url, profileID: profileID)
    }
    private func entries() throws -> [Entry] {
        let pointers = root.appendingPathComponent("pointers")
        guard FileManager.default.fileExists(atPath: pointers.path) else { return [] }
        try requireDirectory(root); try requireDirectory(pointers)
        var result: [Entry] = []
        for file in try FileManager.default.contentsOfDirectory(at: pointers, includingPropertiesForKeys: nil) {
            guard file.pathExtension == "json", let id = UUID(uuidString: file.deletingPathExtension().lastPathComponent) else { continue }
            guard result.count < 128 else { throw LocalResourceAttachmentError.exceedsLimit }
            result.append(try readEntry(file, profileID: id))
        }
        return result
    }
    private func readEntry(_ url: URL, profileID: UUID) throws -> Entry {
        let entry = try JSONDecoder().decode(Entry.self, from: read(url, maximum: 32 * 1024))
        try entry.binding.validate()
        guard entry.schemaVersion == 1, entry.binding.profileID == profileID, !entry.resources.isEmpty else {
            throw LocalResourceAttachmentError.invalidContent
        }
        do { try SnapshotResources.validate(entry.resources) } catch { throw LocalResourceAttachmentError.invalidContent }
        for resource in entry.resources {
            guard resource.digest.utf8.count == 64,
                  resource.digest.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
                throw LocalResourceAttachmentError.invalidContent
            }
        }
        return entry
    }
    private func pointer(_ id: UUID) -> URL { root.appendingPathComponent("pointers").appendingPathComponent(id.uuidString + ".json") }
    private func object(_ id: UUID) -> URL { root.appendingPathComponent("objects").appendingPathComponent(id.uuidString) }
    private func requireDirectory(_ url: URL) throws {
        let values = try url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard values.isDirectory == true, values.isSymbolicLink != true else { throw LocalResourceAttachmentError.invalidContent }
    }
    private func createDirectories() throws {
        for directory in [root, root.appendingPathComponent("pointers"), root.appendingPathComponent("objects")] {
            if FileManager.default.fileExists(atPath: directory.path) { try requireDirectory(directory) }
            else { try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]); try requireDirectory(directory) }
        }
        var url = root, values = URLResourceValues(); values.isExcludedFromBackup = true
        try url.setResourceValues(values)
    }
    private func read(_ url: URL, maximum: Int) throws -> Data {
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true else { throw LocalResourceAttachmentError.invalidContent }
        let file = try FileHandle(forReadingFrom: url); defer { try? file.close() }
        let content = try file.read(upToCount: maximum + 1) ?? Data()
        guard content.count <= maximum else { throw LocalResourceAttachmentError.exceedsLimit }
        return content
    }
    private func publish(_ content: Data, for profileID: UUID) throws {
        let staging = root.appendingPathComponent("pointers").appendingPathComponent(UUID().uuidString + ".pending")
        defer {
            if FileManager.default.fileExists(atPath: staging.path) {
                do { try FileManager.default.removeItem(at: staging) } catch { cleanupPending = true }
            }
        }
        // 权限设置也必须在提交前完成，避免指针已替换后抛错并删除它引用的新对象。
        try write(content, to: staging)
        try Task.checkCancellation()
        let destination = pointer(profileID)
        let status = staging.path.withCString { source in destination.path.withCString { Darwin.rename(source, $0) } }
        guard status == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }
    private func write(_ content: Data, to url: URL) throws {
        #if os(iOS) || os(tvOS)
        try content.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        #else
        try content.write(to: url, options: .atomic)
        #endif
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}
