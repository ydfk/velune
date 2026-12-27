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
    let target: RuntimeTarget?
    let adapterVersion: Int?
    let coreVersion: String?
    let coreSettingsDigest: String?
    let adaptationReportDigest: String?
}

public enum RuntimeBuildLoadResult: Sendable {
    case hit(ReadyRuntimeBuild)
    case missing
    case versionMismatch
    case corrupted
}

// 宿主进程是唯一写入者；与扩展运行快照、原始配置和同步资料分别存放。
public actor PreparedProfileCache {
    private let root: URL
    private let maximumBytes: Int
    private let maximumEntries: Int
    private var generations: [String: UUID] = [:]
    private var pending = Set<UUID>()
    public private(set) var cleanupPending = false

    public init(root: URL, maximumBytes: Int = 128 * 1024 * 1024, maximumEntries: Int = 16) {
        self.root = root
        self.maximumBytes = min(max(maximumBytes, 1), 128 * 1024 * 1024)
        self.maximumEntries = min(max(maximumEntries, 1), 16)
    }

    public func load(profileID: UUID, sourceRevisionID: UUID, source: Data, localAttachmentRevisionID: UUID? = nil, target: RuntimeTarget = .appleTunnel) throws -> PreparedProfile? {
        guard !source.isEmpty, source.count <= SnapshotReader.maximumSize else { throw PreparationCacheError.invalidEntry }
        guard let file = existingPointer(profileID, target: target) else { return nil }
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
        let report = try loadAdaptationReport(in: directory, expectedDigest: entry.adaptationReportDigest)
        let bytes = snapshot.yaml.count + snapshot.resources.reduce(0) { $0 + $1.content.count } + catalogBytes
        // 大小预算与经过哈希验证的实际文件一致。
        guard bytes == entry.payloadBytes else { throw PreparationCacheError.invalidEntry }
        return PreparedProfile(
            snapshot: snapshot,
            sourceRevisionID: sourceRevisionID,
            preparedAt: entry.preparedAt,
            catalog: catalog,
            catalogAvailability: entry.catalogAvailability,
            localAttachmentRevisionID: entry.localAttachmentRevisionID,
            target: entry.target ?? .appleTunnel,
            adaptationReport: report
        )
    }

    /// 仅读取并校验启动必需集合（运行 YAML、Geo 文件位置与适配摘要），绝不读取离线目录或全量规则资源字节。
    public func loadRuntimeBuild(
        profileID: UUID,
        sourceRevisionID: UUID,
        source: Data,
        localAttachmentRevisionID: UUID? = nil,
        target: RuntimeTarget = .appleTunnel,
        coreSettingsDigest: String = CoreSettings.default.digest,
        now: Date = Date(),
        maxFreshAge: TimeInterval = 3600
    ) -> RuntimeBuildLoadResult {
        guard !source.isEmpty, source.count <= SnapshotReader.maximumSize else { return .corrupted }
        guard let file = existingPointer(profileID, target: target) else { return .missing }
        do {
            try requireDirectory(root)
            try requireDirectory(root.appendingPathComponent("pointers"))
            try requireDirectory(root.appendingPathComponent("objects"))
            let entry = try readEntry(file)
            guard entry.profileID == profileID else { return .corrupted }
            if entry.sourceRevisionID != sourceRevisionID ||
                entry.sourceDigest != SnapshotReader.digest(source) ||
                entry.localAttachmentRevisionID != localAttachmentRevisionID {
                return .versionMismatch
            }
            if let entryTarget = entry.target, entryTarget != target {
                return .versionMismatch
            }
            if let entryAdapter = entry.adapterVersion, entryAdapter != AdaptationReport.currentAdapterVersion {
                return .versionMismatch
            }
            if let entryCore = entry.coreVersion, entryCore != AdaptationReport.currentCoreVersion {
                return .versionMismatch
            }
            if (entry.coreSettingsDigest ?? CoreSettings.default.digest) != coreSettingsDigest {
                return .versionMismatch
            }
            let directory = object(entry.entryID)
            try requireDirectory(directory)
            let config = try SnapshotReader.configuration(for: entry.snapshotRevisionID, in: directory)
            guard config.profileID == profileID else { return .corrupted }
            let report = try? loadAdaptationReport(in: directory, expectedDigest: entry.adaptationReportDigest)
            // 离线目录损坏或缺失不阻挡热连接启动，仅标注可用性供节点页按需再生。
            var availability = entry.catalogAvailability
            if let digest = entry.catalogDigest {
                let catalogURL = directory.appendingPathComponent("catalog.json")
                if let content = try? read(catalogURL, maximum: OfflineNodeCatalog.maximumBytes),
                   SnapshotReader.digest(content) == digest {
                    availability = .available
                } else {
                    availability = .unavailable
                }
            }
            let age = now.timeIntervalSince(entry.preparedAt)
            let isStale = !(age >= 0 && age <= maxFreshAge)
            let geoBytes = config.runtimeResources.reduce(0) { $0 + $1.byteCount }
            return .hit(ReadyRuntimeBuild(
                profileID: profileID,
                sourceRevisionID: sourceRevisionID,
                target: entry.target ?? .appleTunnel,
                snapshotRevisionID: config.revisionID,
                yaml: config.yaml,
                geoResourceLocations: config.runtimeResources,
                resourceCount: report?.resourceCount ?? config.runtimeResources.count,
                resourceTotalBytes: report?.resourceTotalBytes ?? geoBytes,
                preparedAt: entry.preparedAt,
                isStale: isStale,
                report: report,
                catalogAvailability: availability
            ))
        } catch {
            return .corrupted
        }
    }

    // 只核对发布指针；调用者必须先完整校验所读取的快照，不能用此方法代替文件校验。
    public func isCurrent(profileID: UUID, sourceRevisionID: UUID, source: Data, snapshotRevisionID: UUID, localAttachmentRevisionID: UUID? = nil, target: RuntimeTarget = .appleTunnel) throws -> Bool {
        guard !source.isEmpty, source.count <= SnapshotReader.maximumSize else { throw PreparationCacheError.invalidEntry }
        guard let file = existingPointer(profileID, target: target) else { return false }
        try requireDirectory(root); try requireDirectory(root.appendingPathComponent("pointers"))
        let entry = try readEntry(file)
        guard entry.profileID == profileID else { throw PreparationCacheError.invalidEntry }
        return entry.sourceRevisionID == sourceRevisionID && entry.sourceDigest == SnapshotReader.digest(source) && entry.snapshotRevisionID == snapshotRevisionID && entry.localAttachmentRevisionID == localAttachmentRevisionID
    }

    @discardableResult
    public func save(profileID: UUID, sourceRevisionID: UUID, source: Data, yaml: Data,
                     resources: [SnapshotResource], catalog: OfflineNodeCatalog?,
                     catalogAvailability: CatalogAvailability, preparedAt: Date = Date(), localAttachmentRevisionID: UUID? = nil,
                     target: RuntimeTarget = .appleTunnel, adaptationReport: AdaptationReport? = nil,
                     coreSettingsDigest: String = CoreSettings.default.digest,
                     validatePublication: (@Sendable () async throws -> Void)? = nil) async throws -> PreparedProfile {
        guard pending.count < 2 else { throw PreparationCacheError.busy }
        guard !source.isEmpty, source.count <= SnapshotReader.maximumSize,
              (catalog != nil) == (catalogAvailability == .available) else { throw PreparationCacheError.invalidEntry }
        guard !yaml.isEmpty, yaml.count <= SnapshotReader.maximumSize else { throw PreparationCacheError.exceedsLimit }
        _ = try SnapshotResources.manifests(for: resources)
        try catalog?.validate()
        let catalogContent = try catalog.map { try JSONEncoder().encode($0) }
        guard (catalogContent?.count ?? 0) <= OfflineNodeCatalog.maximumBytes else { throw PreparationCacheError.exceedsLimit }
        let reportContent = try adaptationReport.map { try JSONEncoder().encode($0) }
        let sourceDigest = SnapshotReader.digest(source)
        let deterministicID = RuntimeVersionKey.snapshotID(
            profileID: profileID,
            sourceRevisionID: sourceRevisionID,
            sourceDigest: sourceDigest,
            localAttachmentRevisionID: localAttachmentRevisionID,
            target: target,
            adapterVersion: adaptationReport?.adapterVersion ?? AdaptationReport.currentAdapterVersion,
            coreVersion: adaptationReport?.coreVersion ?? AdaptationReport.currentCoreVersion,
            coreSettingsDigest: coreSettingsDigest,
            compiledYAMLDigest: SnapshotReader.digest(yaml),
            resourceManifestDigest: RuntimeVersionKey.resourceManifestDigest(for: resources)
        )
        let snapshot = RuntimeSnapshot(profileID: profileID, revisionID: deterministicID, yaml: yaml, resources: resources, sourceRevisionID: sourceRevisionID)
        let count = yaml.count + resources.reduce(0) { $0 + $1.content.count } + (catalogContent?.count ?? 0)
        guard count <= maximumBytes else { throw PreparationCacheError.exceedsLimit }
        let genKey = pointerKey(profileID, target: target)
        let ticket = UUID(), id = UUID()
        generations[genKey] = ticket; pending.insert(id)
        let directory = object(id)
        var published = false
        defer {
            pending.remove(id)
            if !published, FileManager.default.fileExists(atPath: directory.path) {
                do { try FileManager.default.removeItem(at: directory) } catch { cleanupPending = true }
            }
            if generations[genKey] == ticket { generations.removeValue(forKey: genKey) }
        }
        try createDirectories()
        try await SnapshotStore(container: directory).saveCandidate(snapshot)
        if let catalogContent { try write(catalogContent, to: directory.appendingPathComponent("catalog.json")) }
        if let reportContent { try write(reportContent, to: directory.appendingPathComponent("adaptation.json")) }
        if let validatePublication { try await validatePublication() }
        try Task.checkCancellation()
        guard generations[genKey] == ticket else { throw CancellationError() }
        let schemaVersion: Int
        if adaptationReport != nil || target != .appleTunnel {
            schemaVersion = 3
        } else {
            schemaVersion = localAttachmentRevisionID == nil ? 1 : 2
        }
        let entry = PreparedEntry(
            schemaVersion: schemaVersion,
            entryID: id,
            profileID: profileID,
            sourceRevisionID: sourceRevisionID,
            sourceDigest: sourceDigest,
            snapshotRevisionID: snapshot.revisionID,
            preparedAt: preparedAt,
            payloadBytes: count,
            catalogDigest: catalogContent.map(SnapshotReader.digest),
            catalogAvailability: catalogAvailability,
            localAttachmentRevisionID: localAttachmentRevisionID,
            target: schemaVersion == 3 ? target : nil,
            adapterVersion: schemaVersion == 3 ? (adaptationReport?.adapterVersion ?? AdaptationReport.currentAdapterVersion) : nil,
            coreVersion: schemaVersion == 3 ? (adaptationReport?.coreVersion ?? AdaptationReport.currentCoreVersion) : nil,
            coreSettingsDigest: coreSettingsDigest,
            adaptationReportDigest: reportContent.map(SnapshotReader.digest)
        )
        let targetPointer = (target == .appleTunnel && adaptationReport == nil)
            ? legacyPointer(profileID)
            : pointerURL(profileID, target: target)
        let excluded: Set<String> = [
            targetPointer.lastPathComponent,
            legacyPointer(profileID).lastPathComponent,
            pointerURL(profileID, target: target).lastPathComponent
        ]
        try evict(toFit: entry, excludingPointers: excluded)
        try publish(try JSONEncoder().encode(entry), destination: targetPointer)
        published = true
        // 旧版本及中断留下的工作目录可重建，不影响原始配置；失败会在显式清理时继续。
        do { try cleanup() } catch { cleanupPending = true }
        return PreparedProfile(
            snapshot: snapshot,
            sourceRevisionID: sourceRevisionID,
            preparedAt: preparedAt,
            catalog: catalog,
            catalogAvailability: catalogAvailability,
            localAttachmentRevisionID: localAttachmentRevisionID,
            target: target,
            adaptationReport: adaptationReport
        )
    }

    public func updateCatalog(profileID: UUID, sourceRevisionID: UUID, source: Data, localAttachmentRevisionID: UUID? = nil, target: RuntimeTarget = .appleTunnel, catalog: OfflineNodeCatalog) throws {
        try catalog.validate()
        let encoded = try JSONEncoder().encode(catalog)
        guard encoded.count <= OfflineNodeCatalog.maximumBytes else { throw PreparationCacheError.exceedsLimit }
        guard let file = existingPointer(profileID, target: target) else { throw PreparationCacheError.missing }
        let entry = try readEntry(file)
        guard entry.profileID == profileID,
              entry.sourceRevisionID == sourceRevisionID,
              entry.sourceDigest == SnapshotReader.digest(source),
              entry.localAttachmentRevisionID == localAttachmentRevisionID else {
            throw PreparationCacheError.versionMismatch
        }
        let directory = object(entry.entryID)
        try requireDirectory(directory)
        let oldCatalogBytes: Int
        if entry.catalogDigest != nil,
           let previous = try? read(directory.appendingPathComponent("catalog.json"), maximum: OfflineNodeCatalog.maximumBytes) {
            oldCatalogBytes = previous.count
        } else {
            oldCatalogBytes = 0
        }
        let nextPayloadBytes = entry.payloadBytes - oldCatalogBytes + encoded.count
        guard nextPayloadBytes > 0, nextPayloadBytes <= maximumBytes else { throw PreparationCacheError.exceedsLimit }
        try write(encoded, to: directory.appendingPathComponent("catalog.json"))
        let updated = PreparedEntry(
            schemaVersion: entry.schemaVersion,
            entryID: entry.entryID,
            profileID: entry.profileID,
            sourceRevisionID: entry.sourceRevisionID,
            sourceDigest: entry.sourceDigest,
            snapshotRevisionID: entry.snapshotRevisionID,
            preparedAt: entry.preparedAt,
            payloadBytes: nextPayloadBytes,
            catalogDigest: SnapshotReader.digest(encoded),
            catalogAvailability: .available,
            localAttachmentRevisionID: entry.localAttachmentRevisionID,
            target: entry.target,
            adapterVersion: entry.adapterVersion,
            coreVersion: entry.coreVersion,
            coreSettingsDigest: entry.coreSettingsDigest,
            adaptationReportDigest: entry.adaptationReportDigest
        )
        try publish(try JSONEncoder().encode(updated), destination: file)
    }

    public func remove(profileID: UUID) throws {
        for target in RuntimeTarget.allCases {
            generations.removeValue(forKey: pointerKey(profileID, target: target))
        }
        for url in [legacyPointer(profileID)] + RuntimeTarget.allCases.map({ pointerURL(profileID, target: $0) }) {
            if FileManager.default.fileExists(atPath: url.path) {
                try FileManager.default.removeItem(at: url)
            }
        }
        try cleanup()
    }

    public func prune(validProfileIDs: Set<UUID>) throws {
        for (url, entry) in try pointerFiles() where !validProfileIDs.contains(entry.profileID) {
            for target in RuntimeTarget.allCases {
                generations.removeValue(forKey: pointerKey(entry.profileID, target: target))
            }
            try FileManager.default.removeItem(at: url)
        }
        try cleanup()
    }

    public func cleanup() throws {
        cleanupPending = true
        guard FileManager.default.fileExists(atPath: root.path) else { cleanupPending = false; return }
        let retained = Set(try pointerFiles().map(\.1.entryID)).union(pending)
        let pointers = root.appendingPathComponent("pointers")
        if FileManager.default.fileExists(atPath: pointers.path) {
            for file in try FileManager.default.contentsOfDirectory(at: pointers, includingPropertiesForKeys: nil) {
                guard file.pathExtension == "pending",
                      isValidPointerStem(file.deletingPathExtension().lastPathComponent) else { continue }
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

    private func evict(toFit candidate: PreparedEntry, excludingPointers: Set<String>) throws {
        var existing = try pointerFiles().filter { !excludingPointers.contains($0.0.lastPathComponent) }
        existing.sort { $0.1.preparedAt == $1.1.preparedAt ? $0.1.entryID.uuidString < $1.1.entryID.uuidString : $0.1.preparedAt < $1.1.preparedAt }
        var bytes = existing.reduce(candidate.payloadBytes) { $0 + $1.1.payloadBytes }
        while existing.count + 1 > maximumEntries || bytes > maximumBytes {
            guard !existing.isEmpty else { throw PreparationCacheError.exceedsLimit }
            let removed = existing.removeFirst()
            try FileManager.default.removeItem(at: removed.0)
            bytes -= removed.1.payloadBytes
        }
    }

    private func pointerFiles() throws -> [(URL, PreparedEntry)] {
        let pointers = root.appendingPathComponent("pointers")
        guard FileManager.default.fileExists(atPath: pointers.path) else { return [] }
        try requireDirectory(pointers)
        var result: [(URL, PreparedEntry)] = []
        for url in try FileManager.default.contentsOfDirectory(at: pointers, includingPropertiesForKeys: nil) {
            guard url.pathExtension == "json" else { continue }
            let stem = url.deletingPathExtension().lastPathComponent
            guard isValidPointerStem(stem) else { continue }
            let entry = try readEntry(url)
            guard stem.hasPrefix(entry.profileID.uuidString) else { throw PreparationCacheError.invalidEntry }
            result.append((url, entry))
        }
        return result
    }

    private func isValidPointerStem(_ stem: String) -> Bool {
        if UUID(uuidString: stem) != nil { return true }
        for target in RuntimeTarget.allCases {
            let suffix = "--" + target.rawValue
            if stem.hasSuffix(suffix), UUID(uuidString: String(stem.dropLast(suffix.count))) != nil {
                return true
            }
        }
        return false
    }

    private func readEntry(_ file: URL) throws -> PreparedEntry {
        let entry = try JSONDecoder().decode(PreparedEntry.self, from: read(file, maximum: 8192))
        let validSchema =
            (entry.schemaVersion == 1 && entry.localAttachmentRevisionID == nil) ||
            (entry.schemaVersion == 2 && entry.localAttachmentRevisionID != nil) ||
            entry.schemaVersion == 3
        guard validSchema,
              entry.payloadBytes > 0,
              entry.payloadBytes <= maximumBytes,
              entry.sourceDigest.count == 64,
              (entry.catalogDigest != nil) == (entry.catalogAvailability == .available) else {
            throw PreparationCacheError.invalidEntry
        }
        return entry
    }

    private func loadAdaptationReport(in directory: URL, expectedDigest: String?) throws -> AdaptationReport? {
        guard let expectedDigest else { return nil }
        let url = directory.appendingPathComponent("adaptation.json")
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let content = try read(url, maximum: 64 * 1024)
        guard SnapshotReader.digest(content) == expectedDigest else { throw PreparationCacheError.invalidEntry }
        return try JSONDecoder().decode(AdaptationReport.self, from: content)
    }

    private func pointerKey(_ id: UUID, target: RuntimeTarget) -> String {
        id.uuidString + "--" + target.rawValue
    }

    private func legacyPointer(_ id: UUID) -> URL {
        root.appendingPathComponent("pointers").appendingPathComponent(id.uuidString + ".json")
    }

    private func pointerURL(_ id: UUID, target: RuntimeTarget) -> URL {
        root.appendingPathComponent("pointers").appendingPathComponent(id.uuidString + "--" + target.rawValue + ".json")
    }

    private func existingPointer(_ id: UUID, target: RuntimeTarget) -> URL? {
        let typed = pointerURL(id, target: target)
        if FileManager.default.fileExists(atPath: typed.path) { return typed }
        // 向后兼容旧版无 target 后缀的指针，仅用于 appleTunnel。
        if target == .appleTunnel {
            let legacy = legacyPointer(id)
            if FileManager.default.fileExists(atPath: legacy.path) { return legacy }
        }
        return nil
    }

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

    private func publish(_ content: Data, destination: URL) throws {
        let staging = root.appendingPathComponent("pointers").appendingPathComponent(UUID().uuidString + ".pending")
        defer {
            if FileManager.default.fileExists(atPath: staging.path) {
                do { try FileManager.default.removeItem(at: staging) } catch { cleanupPending = true }
            }
        }
        // 提交前完成权限设置；提交后不再执行会抛错并误删已发布对象的步骤。
        try write(content, to: staging)
        try Task.checkCancellation()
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
