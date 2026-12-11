import Foundation

public struct SyncQueueCounts: Equatable, Sendable {
    public let queued: Int
    public let received: Int
    public let receipts: Int
    public let blocked: Int
    public let payloadBytes: Int
    public let engineStateBytes: Int
}
public struct SyncQueueInspection: Identifiable, Sendable {
    public let scope: SyncSpace
    public let counts: SyncQueueCounts?
    public var id: String { scope.accountDigest + "." + scope.spaceID.uuidString }
}
public struct SyncQueueScan: Sendable {
    public let entries: [SyncQueueInspection]
    public let unrecognizedEntries: Int
    public let truncated: Bool
    public var isComplete: Bool { !truncated && unrecognizedEntries == 0 && entries.allSatisfy { $0.counts != nil } }
}

// 只读发现已存在的账号/空间目录；损坏库保留在报告中，不冒充空队列。
public actor SyncQueueCatalog {
    public static let maximumNamespaces = 256
    private let root: URL
    public init(root: URL) { self.root = root }
    public func scan() async throws -> SyncQueueScan {
        try Task.checkCancellation()
        guard root.isFileURL else { throw SyncStoreError.corruptStore }
        guard (try? FileManager.default.destinationOfSymbolicLink(atPath: root.path)) == nil else { throw SyncStoreError.corruptStore }
        guard FileManager.default.fileExists(atPath: root.path) else {
            return SyncQueueScan(entries: [], unrecognizedEntries: 0, truncated: false)
        }
        guard try isDirectory(root) else { throw SyncStoreError.corruptStore }
        var entries: [SyncQueueInspection] = [], unknown = 0, truncated = false
        let accounts = try children(root)
        accountLoop: for account in accounts {
            try Task.checkCancellation()
            guard Self.isDigest(account.lastPathComponent), (try? isDirectory(account)) == true else { unknown += 1; continue }
            let spaces: [URL]
            do { spaces = try children(account) }
            catch { unknown += 1; continue }
            for directory in spaces {
                try Task.checkCancellation()
                guard entries.count < Self.maximumNamespaces else { truncated = true; break accountLoop }
                guard let id = UUID(uuidString: directory.lastPathComponent), id.uuidString == directory.lastPathComponent else { unknown += 1; continue }
                let scope = SyncSpace(accountDigest: account.lastPathComponent, spaceID: id)
                do {
                    guard try isDirectory(directory) else { throw SyncStoreError.corruptStore }
                    let reader = try SyncOutboxStore(inspectingExistingAt: directory.appendingPathComponent("sync.sqlite"), scope: scope)
                    let counts = try await reader.inspectionCounts()
                    try Task.checkCancellation()
                    entries.append(SyncQueueInspection(scope: scope, counts: counts))
                } catch is CancellationError { throw CancellationError() }
                catch { entries.append(SyncQueueInspection(scope: scope, counts: nil)) }
            }
        }
        try Task.checkCancellation()
        return SyncQueueScan(entries: entries.sorted { $0.id < $1.id }, unrecognizedEntries: unknown, truncated: truncated)
    }
    private func children(_ directory: URL) throws -> [URL] {
        try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            .filter { $0.lastPathComponent != ".DS_Store" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
    }
    private func isDirectory(_ url: URL) throws -> Bool {
        let values = try url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        return values.isDirectory == true && values.isSymbolicLink != true
    }
    private static func isDigest(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
}
