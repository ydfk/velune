import Darwin
import Foundation

private struct PreparedEntry: Codable {
    let schemaVersion: Int
    let entryID: UUID
    let profileID: UUID
    let sourceRevisionID: UUID
    let sourceDigest: String
    let snapshotRevisionID: UUID
    let preparedAt: Date
    let payloadBytes: Int
    let catalogDigest: String?
    let catalogAvailability: CatalogAvailability
    let localAttachmentRevisionID: UUID?
}

// 宿主进程是唯一写入者；与扩展运行快照、原始配置和同步资料分别存放。
public actor PreparedProfileCache {
    private let root: URL
    private let maximumBytes: Int
    private let maximumEntries: Int
    private var generations: [UUID: UUID] = [:]
    private var pending = Set<UUID>()
    public private(set) var cleanupPending = false

    public init(root: URL, maximumBytes: Int = 128 * 1024 * 1024, maximumEntries: Int = 16) {
        self.root = root
        self.maximumBytes = min(max(maximumBytes, 1), 128 * 1024 * 1024)
        self.maximumEntries = min(max(maximumEntries, 1), 16)
    }

    public func load(profileID: UUID, sourceRevisionID: UUID, source: Data, localAttachmentRevisionID: UUID? = nil) throws -> PreparedProfile? {
        guard !source.isEmpty, source.count <= SnapshotReader.maximumSize else { throw PreparationCacheError.invalidEntry }
        let file = pointer(profileID)
        guard FileManager.default.fileExists(atPath: file.path) else { return nil }
        try requireDirectory(root)
        try requireDirectory(root.appendingPathComponent("pointers"))
        try requireDirectory(root.appendingPathComponent("objects"))
        let entry = try readEntry(file)
        guard entry.profileID == profileID else { throw PreparationCacheError.invalidEntry }
        guard entry.sourceRevisionID == sourceRevisionID, entry.sourceDigest == SnapshotReader.digest(source),
              entry.localAttachmentRevisionID == localAttachmentRevisionID else { return nil }
        let directory = object(entry.entryID)
        try requireDirectory(directory)
        let snapshot = try SnapshotReader.revision(entry.snapshotRevisionID, in: directory)
        guard snapshot.profileID == profileID else { throw PreparationCacheError.invalidEntry }
        let catalog: OfflineNodeCatalog?
        var catalogBytes = 0
        if let digest = entry.catalogDigest {
            let content = try read(directory.appendingPathComponent("catalog.json"), maximum: OfflineNodeCatalog.maximumBytes)
            guard SnapshotReader.digest(content) == digest else { throw PreparationCacheError.invalidEntry }
            let decoded = try JSONDecoder().decode(OfflineNodeCatalog.self, from: content)
            try decoded.validate()
            catalog = decoded
            catalogBytes = content.count
        } else { catalog = nil }
        let bytes = snapshot.yaml.count + snapshot.resources.reduce(0) { $0 + $1.content.count } + catalogBytes
        // 大小预算与经过哈希验证的实际文件一致。
        guard bytes == entry.payloadBytes else { throw PreparationCacheError.invalidEntry }
        return PreparedProfile(snapshot: snapshot, sourceRevisionID: sourceRevisionID, preparedAt: entry.preparedAt,
                               catalog: catalog, catalogAvailability: entry.catalogAvailability, localAttachmentRevisionID: entry.localAttachmentRevisionID)
    }

    // 只核对发布指针；调用者必须先完整校验所读取的快照，不能用此方法代替文件校验。
    public func isCurrent(profileID: UUID, sourceRevisionID: UUID, source: Data, snapshotRevisionID: UUID, localAttachmentRevisionID: UUID? = nil) throws -> Bool {
        guard !source.isEmpty, source.count <= SnapshotReader.maximumSize else { throw PreparationCacheError.invalidEntry }
        let file = pointer(profileID)
        guard FileManager.default.fileExists(atPath: file.path) else { return false }
        try requireDirectory(root); try requireDirectory(root.appendingPathComponent("pointers"))
        let entry = try readEntry(file)
        guard entry.profileID == profileID else { throw PreparationCacheError.invalidEntry }
        return entry.sourceRevisionID == sourceRevisionID && entry.sourceDigest == SnapshotReader.digest(source) && entry.snapshotRevisionID == snapshotRevisionID && entry.localAttachmentRevisionID == localAttachmentRevisionID
    }

    @discardableResult
    public func save(profileID: UUID, sourceRevisionID: UUID, source: Data, yaml: Data,
                     resources: [SnapshotResource], catalog: OfflineNodeCatalog?,
                     catalogAvailability: CatalogAvailability, preparedAt: Date = Date(), localAttachmentRevisionID: UUID? = nil,
                     validatePublication: (@Sendable () async throws -> Void)? = nil) async throws -> PreparedProfile {
        guard pending.count < 2 else { throw PreparationCacheError.busy }
        guard !source.isEmpty, source.count <= SnapshotReader.maximumSize,
              (catalog != nil) == (catalogAvailability == .available) else { throw PreparationCacheError.invalidEntry }
        guard !yaml.isEmpty, yaml.count <= SnapshotReader.maximumSize else { throw PreparationCacheError.exceedsLimit }
        _ = try SnapshotResources.manifests(for: resources)
        try catalog?.validate()
        let catalogContent = try catalog.map { try JSONEncoder().encode($0) }
        guard (catalogContent?.count ?? 0) <= OfflineNodeCatalog.maximumBytes else { throw PreparationCacheError.exceedsLimit }
        let snapshot = RuntimeSnapshot(profileID: profileID, yaml: yaml, resources: resources)
        let count = yaml.count + resources.reduce(0) { $0 + $1.content.count } + (catalogContent?.count ?? 0)
        guard count <= maximumBytes else { throw PreparationCacheError.exceedsLimit }
        let ticket = UUID(), id = UUID()
        generations[profileID] = ticket; pending.insert(id)
        let directory = object(id)
        var published = false
        defer {
            pending.remove(id)
            if !published, FileManager.default.fileExists(atPath: directory.path) {
                do { try FileManager.default.removeItem(at: directory) } catch { cleanupPending = true }
            }
            if generations[profileID] == ticket { generations.removeValue(forKey: profileID) }
        }
        try createDirectories()
        try await SnapshotStore(container: directory).saveCandidate(snapshot)
        if let catalogContent { try write(catalogContent, to: directory.appendingPathComponent("catalog.json")) }
        if let validatePublication { try await validatePublication() }
        try Task.checkCancellation()
        guard generations[profileID] == ticket else { throw CancellationError() }
        let entry = PreparedEntry(schemaVersion: localAttachmentRevisionID == nil ? 1 : 2, entryID: id, profileID: profileID,
            sourceRevisionID: sourceRevisionID, sourceDigest: SnapshotReader.digest(source),
            snapshotRevisionID: snapshot.revisionID, preparedAt: preparedAt, payloadBytes: count,
            catalogDigest: catalogContent.map(SnapshotReader.digest), catalogAvailability: catalogAvailability,
            localAttachmentRevisionID: localAttachmentRevisionID)
        try evict(toFit: entry)
        try publish(try JSONEncoder().encode(entry), profileID: profileID)
        published = true
        // 旧版本及中断留下的工作目录可重建，不影响原始配置；失败会在显式清理时继续。
        do { try cleanup() } catch { cleanupPending = true }
        return PreparedProfile(snapshot: snapshot, sourceRevisionID: sourceRevisionID, preparedAt: preparedAt,
                               catalog: catalog, catalogAvailability: catalogAvailability, localAttachmentRevisionID: localAttachmentRevisionID)
    }

    public func remove(profileID: UUID) throws {
        generations.removeValue(forKey: profileID)
        let file = pointer(profileID)
        if FileManager.default.fileExists(atPath: file.path) { try FileManager.default.removeItem(at: file) }
        try cleanup()
    }

    public func prune(validProfileIDs: Set<UUID>) throws {
        for entry in try entries() where !validProfileIDs.contains(entry.profileID) {
            generations.removeValue(forKey: entry.profileID)
            try FileManager.default.removeItem(at: pointer(entry.profileID))
        }
        try cleanup()
    }

    public func cleanup() throws {
        cleanupPending = true
        guard FileManager.default.fileExists(atPath: root.path) else { cleanupPending = false; return }
        let retained = Set(try entries().map(\.entryID)).union(pending)
        let pointers = root.appendingPathComponent("pointers")
        if FileManager.default.fileExists(atPath: pointers.path) {
            for file in try FileManager.default.contentsOfDirectory(at: pointers, includingPropertiesForKeys: nil) {
                guard file.pathExtension == "pending", UUID(uuidString: file.deletingPathExtension().lastPathComponent) != nil else { continue }
                let values = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                guard values.isRegularFile == true, values.isSymbolicLink != true else { throw PreparationCacheError.invalidEntry }
                try FileManager.default.removeItem(at: file)
            }
        }
        let objects = root.appendingPathComponent("objects")
        guard FileManager.default.fileExists(atPath: objects.path) else { cleanupPending = false; return }
        try requireDirectory(objects)
        for file in try FileManager.default.contentsOfDirectory(at: objects, includingPropertiesForKeys: nil) {
            guard let id = UUID(uuidString: file.lastPathComponent), !retained.contains(id) else { continue }
            try FileManager.default.removeItem(at: file)
        }
        cleanupPending = false
    }

    private func evict(toFit candidate: PreparedEntry) throws {
        var existing = try entries(excluding: candidate.profileID)
        existing.sort { $0.preparedAt == $1.preparedAt ? $0.entryID.uuidString < $1.entryID.uuidString : $0.preparedAt < $1.preparedAt }
        var bytes = existing.reduce(candidate.payloadBytes) { $0 + $1.payloadBytes }
        while existing.count + 1 > maximumEntries || bytes > maximumBytes {
            guard !existing.isEmpty else { throw PreparationCacheError.exceedsLimit }
            let removed = existing.removeFirst()
            try FileManager.default.removeItem(at: pointer(removed.profileID))
            bytes -= removed.payloadBytes
        }
    }

    private func entries(excluding excluded: UUID? = nil) throws -> [PreparedEntry] {
        let pointers = root.appendingPathComponent("pointers")
        guard FileManager.default.fileExists(atPath: pointers.path) else { return [] }
        try requireDirectory(pointers)
        return try FileManager.default.contentsOfDirectory(at: pointers, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "json" && UUID(uuidString: $0.deletingPathExtension().lastPathComponent) != nil
                && UUID(uuidString: $0.deletingPathExtension().lastPathComponent) != excluded }
            .map {
                let entry = try readEntry($0)
                guard entry.profileID.uuidString == $0.deletingPathExtension().lastPathComponent else { throw PreparationCacheError.invalidEntry }
                return entry
            }
    }

    private func readEntry(_ file: URL) throws -> PreparedEntry {
        let entry = try JSONDecoder().decode(PreparedEntry.self, from: read(file, maximum: 4096))
        guard ((entry.schemaVersion == 1 && entry.localAttachmentRevisionID == nil) || (entry.schemaVersion == 2 && entry.localAttachmentRevisionID != nil)), entry.payloadBytes > 0, entry.payloadBytes <= maximumBytes,
              entry.sourceDigest.count == 64,
              (entry.catalogDigest != nil) == (entry.catalogAvailability == .available) else { throw PreparationCacheError.invalidEntry }
        return entry
    }
    private func pointer(_ id: UUID) -> URL { root.appendingPathComponent("pointers").appendingPathComponent(id.uuidString + ".json") }
    private func object(_ id: UUID) -> URL { root.appendingPathComponent("objects").appendingPathComponent(id.uuidString) }
    private func requireDirectory(_ directory: URL) throws {
        let values = try directory.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard values.isDirectory == true, values.isSymbolicLink != true else { throw PreparationCacheError.invalidEntry }
    }
    private func createDirectories() throws {
        for directory in [root, root.appendingPathComponent("pointers"), root.appendingPathComponent("objects")] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try requireDirectory(directory)
        }
        var excludedRoot = root, values = URLResourceValues()
        values.isExcludedFromBackup = true
        try excludedRoot.setResourceValues(values)
    }
    private func read(_ url: URL, maximum: Int) throws -> Data {
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true else { throw PreparationCacheError.invalidEntry }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let content = try file.read(upToCount: maximum + 1) ?? Data()
        guard content.count <= maximum else { throw PreparationCacheError.exceedsLimit }
        return content
    }
    private func publish(_ content: Data, profileID: UUID) throws {
        let staging = root.appendingPathComponent("pointers").appendingPathComponent(UUID().uuidString + ".pending")
        defer {
            if FileManager.default.fileExists(atPath: staging.path) {
                do { try FileManager.default.removeItem(at: staging) } catch { cleanupPending = true }
            }
        }
        // 提交前完成权限设置；提交后不再执行会抛错并误删已发布对象的步骤。
        try write(content, to: staging)
        try Task.checkCancellation()
        let destination = pointer(profileID)
        let status = staging.path.withCString { source in destination.path.withCString { Darwin.rename(source, $0) } }
        guard status == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }
    private func write(_ content: Data, to destination: URL) throws {
        #if os(iOS) || os(tvOS)
        try content.write(to: destination, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        #else
        try content.write(to: destination, options: .atomic)
        #endif
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destination.path)
    }
}
