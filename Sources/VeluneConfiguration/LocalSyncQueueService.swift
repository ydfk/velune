import Foundation
#if SWIFT_PACKAGE
import VeluneSync
#endif

public struct LocalSyncQueueNamespace: Identifiable, Sendable {
    public let id: String
    public let spaceID: UUID
    public let isCurrent: Bool
    public let library: LibraryQueueNamespace?
    public let transport: SyncQueueInspection?
}
public struct LocalSyncQueueReport: Sendable {
    public let readAt: Date
    public let frozen: Int
    public let frozenBytes: Int
    public let namespaces: [LocalSyncQueueNamespace]
    public let transportUnavailable: Bool
    public let unrecognizedEntries: Int
    public let truncated: Bool
    public let ambiguousAssociations: Int
    public var isComplete: Bool {
        !transportUnavailable && unrecognizedEntries == 0 && !truncated && ambiguousAssociations == 0 &&
            namespaces.allSatisfy { ($0.transport == nil || $0.transport?.counts != nil) && ($0.library?.orphanedExports ?? 0) == 0 }
    }
}
public protocol LocalSyncQueueReading: Sendable {
    func inspect() async throws -> LocalSyncQueueReport
}

// 盘点不解析云端工厂、不读取钥匙串，也不停止或推进同步；结果仅是读取时统计。
public actor LocalSyncQueueService: LocalSyncQueueReading {
    private let library: ProfileLibrary
    private let catalog: SyncQueueCatalog
    public init(library: ProfileLibrary, root: URL) { self.library = library; catalog = SyncQueueCatalog(root: root) }
    public func inspect() async throws -> LocalSyncQueueReport {
        let readAt = Date(), local = try await library.localQueueInventory()
        let scan: SyncQueueScan?
        do { scan = try await catalog.scan() }
        catch is CancellationError { throw CancellationError() }
        catch { scan = nil }
        try Task.checkCancellation()
        guard try await library.activeSyncBinding() == local.active else { throw ProfileLibraryError.revisionConflict }
        var namespaces = local.namespaces.map { group in
            LocalSyncQueueNamespace(id: "library." + group.id, spaceID: group.spaceID,
                isCurrent: local.active?.accountStorageID == group.accountStorageID && local.active?.spaceID == group.spaceID,
                library: group, transport: nil)
        }
        var ambiguous = 0
        for entry in scan?.entries ?? [] {
            let matches = namespaces.indices.filter { index in
                namespaces[index].library?.accountDigest == entry.scope.accountDigest && namespaces[index].spaceID == entry.scope.spaceID
            }
            if matches.count == 1, let index = matches.first {
                let original = namespaces[index]
                namespaces[index] = LocalSyncQueueNamespace(id: original.id, spaceID: original.spaceID,
                    isCurrent: original.isCurrent, library: original.library, transport: entry)
            } else {
                if matches.count > 1 { ambiguous += 1 }
                namespaces.append(LocalSyncQueueNamespace(id: "transport." + entry.id, spaceID: entry.scope.spaceID,
                    isCurrent: false, library: nil, transport: entry))
            }
        }
        namespaces.sort { $0.isCurrent == $1.isCurrent ? $0.id < $1.id : $0.isCurrent }
        return LocalSyncQueueReport(readAt: readAt, frozen: local.frozen, frozenBytes: local.frozenBytes,
            namespaces: namespaces, transportUnavailable: scan == nil, unrecognizedEntries: scan?.unrecognizedEntries ?? 0,
            truncated: scan?.truncated ?? false, ambiguousAssociations: ambiguous)
    }
}
