import CloudKit
import Foundation
import SwiftData

public enum SyncStoreError: Error { case invalidRecord, wrongSpace, budgetExceeded, corruptStore }

@Model final class StoredSyncEnvelope {
    @Attribute(.unique) var profileID: UUID
    var revisionID: UUID
    var payload: Data
    init(record: EncryptedSyncRecord, payload: Data) {
        profileID = record.version.profileID; revisionID = record.version.revisionID; self.payload = payload
    }
}

@Model final class StoredSyncCheckpoint {
    @Attribute(.unique) var key: String
    var schemaVersion: Int
    var accountDigest: String
    var spaceID: UUID
    var engineState: Data?
    init(scope: SyncSpace) {
        key = "checkpoint"; schemaVersion = 1; accountDigest = scope.accountDigest; spaceID = scope.spaceID
    }
}

// 每个账号和同步空间独立建库；切换账号不会把旧空间的待办作为新空间上传。
public actor SyncOutboxStore {
    public static let maximumRecords = 128
    public static let maximumPayloadBytes = 128 * 1024 * 1024
    public static let maximumEngineStateBytes = 4 * 1024 * 1024
    public nonisolated let scope: SyncSpace
    private let container: ModelContainer
    let context: ModelContext

    public init(root: URL, scope: SyncSpace) throws {
        guard scope.isValid else { throw SyncStoreError.wrongSpace }
        self.scope = scope
        var directory = root.appendingPathComponent(scope.accountDigest, isDirectory: true)
            .appendingPathComponent(scope.spaceID.uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let values = try directory.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard values.isDirectory == true, values.isSymbolicLink != true else { throw SyncStoreError.corruptStore }
        var excluded = URLResourceValues(); excluded.isExcludedFromBackup = true
        try directory.setResourceValues(excluded)
        #if os(iOS) || os(tvOS)
        try FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: directory.path)
        #endif
        let schema = Self.modelSchema()
        let configuration = ModelConfiguration(schema: schema, url: directory.appendingPathComponent("sync.sqlite"), cloudKitDatabase: .none)
        container = try ModelContainer(for: schema, configurations: [configuration])
        context = ModelContext(container); context.autosaveEnabled = false
        let checkpoints = try context.fetch(FetchDescriptor<StoredSyncCheckpoint>())
        guard checkpoints.count <= 1 else { throw SyncStoreError.corruptStore }
        if let checkpoint = checkpoints.first {
            guard checkpoint.key == "checkpoint", checkpoint.schemaVersion == 1,
                  checkpoint.accountDigest == scope.accountDigest, checkpoint.spaceID == scope.spaceID,
                  (checkpoint.engineState?.count ?? 0) <= Self.maximumEngineStateBytes else { throw SyncStoreError.wrongSpace }
        } else {
            guard try context.fetchCount(FetchDescriptor<StoredSyncEnvelope>()) == 0 else { throw SyncStoreError.corruptStore }
            context.insert(StoredSyncCheckpoint(scope: scope))
            try context.save()
        }
    }

    // 盘点只能打开现有库，不能补建目录或检查点，也不能提交变化。
    init(inspectingExistingAt url: URL, scope: SyncSpace) throws {
        guard scope.isValid, url.isFileURL else { throw SyncStoreError.wrongSpace }
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true else { throw SyncStoreError.corruptStore }
        self.scope = scope
        let schema = Self.modelSchema()
        let configuration = ModelConfiguration(schema: schema, url: url, allowsSave: false, cloudKitDatabase: .none)
        container = try ModelContainer(for: schema, configurations: [configuration])
        context = ModelContext(container); context.autosaveEnabled = false
        let checkpoints = try context.fetch(FetchDescriptor<StoredSyncCheckpoint>())
        guard checkpoints.count == 1, let checkpoint = checkpoints.first,
              checkpoint.key == "checkpoint", checkpoint.schemaVersion == 1,
              checkpoint.accountDigest == scope.accountDigest, checkpoint.spaceID == scope.spaceID,
              (checkpoint.engineState?.count ?? 0) <= Self.maximumEngineStateBytes else { throw SyncStoreError.corruptStore }
    }
    private static func modelSchema() -> Schema {
        Schema([StoredSyncEnvelope.self, StoredSyncCheckpoint.self, StoredSyncCandidate.self, StoredSyncUploadReceipt.self, StoredSyncBlockedVersion.self])
    }
    func inspectionCounts() throws -> SyncQueueCounts {
        let outgoing = try rows()
        for row in outgoing { try Task.checkCancellation(); _ = try decode(row) }
        // 验证结构和空间，不解密资料，也不构造 CKContainer 或推进候选状态。
        let incoming = try candidates()
        let receipts = try uploadReceipts(), blocked = try blockedVersions()
        try Task.checkCancellation()
        let incomingBytes = try candidateRows().reduce(0) { $0 + $1.payload.count }
        return SyncQueueCounts(queued: outgoing.count, received: incoming.count,
            receipts: receipts.count, blocked: blocked.count,
            payloadBytes: outgoing.reduce(0) { $0 + $1.payload.count } + incomingBytes,
            engineStateBytes: try engineStateData()?.count ?? 0)
    }

    public func pendingRecords() throws -> [EncryptedSyncRecord] {
        try rows().map { try decode($0) }.sorted { $0.version.profileID.uuidString < $1.version.profileID.uuidString }
    }

    public func enqueue(_ record: EncryptedSyncRecord) throws {
        guard record.isValid else { throw SyncStoreError.invalidRecord }
        guard record.spaceID == scope.spaceID else { throw SyncStoreError.wrongSpace }
        if try hasUploadReceipt(for: record) { return }
        let payload = try JSONEncoder().encode(record)
        let existing = try rows()
        let replacing = existing.first { $0.profileID == record.version.profileID }
        if let replacing { _ = try decode(replacing) }
        // 同一版本只能重放相同密文；不同密文不得悄悄替换已排队的版本。
        if let replacing, replacing.revisionID == record.version.revisionID {
            guard try decode(replacing) == record else { throw SyncStoreError.invalidRecord }
            return
        }
        let total = existing.reduce(0) { $0 + $1.payload.count } - (replacing?.payload.count ?? 0) + payload.count
        guard existing.count + (replacing == nil ? 1 : 0) <= Self.maximumRecords,
              total <= Self.maximumPayloadBytes else { throw SyncStoreError.budgetExceeded }
        if let replacing { replacing.revisionID = record.version.revisionID; replacing.payload = payload }
        else { context.insert(StoredSyncEnvelope(record: record, payload: payload)) }
        try save()
    }

    @discardableResult
    public func acknowledge(_ versions: [SyncRecordVersion]) throws -> Int {
        try checkpoint(serializationData: try engineStateData(), acknowledged: versions)
    }

    public func restoreEngineState() throws -> CKSyncEngine.State.Serialization? {
        try engineStateData().map { try JSONDecoder().decode(CKSyncEngine.State.Serialization.self, from: $0) }
    }

    // 状态令牌与成功回执在同一事务提交，失败时一并回滚；迟到回执不清除新版本。
    @discardableResult
    public func saveEngineState(_ state: CKSyncEngine.State.Serialization, acknowledged: [SyncRecordVersion] = []) throws -> Int {
        try checkpoint(serializationData: JSONEncoder().encode(state), acknowledged: acknowledged)
    }

    func engineStateData() throws -> Data? { try checkpointRow().engineState }

    @discardableResult
    func checkpoint(serializationData: Data?, acknowledged: [SyncRecordVersion]) throws -> Int {
        guard (serializationData?.count ?? 0) <= Self.maximumEngineStateBytes else { throw SyncStoreError.budgetExceeded }
        let requested = Set(acknowledged.map { "\($0.profileID)|\($0.revisionID)" })
        let checkpoint = try checkpointRow()
        let matched = try rows().filter { requested.contains("\($0.profileID)|\($0.revisionID)") }
        for row in matched { context.delete(row) }
        checkpoint.engineState = serializationData
        try save()
        return matched.count
    }

    func rows() throws -> [StoredSyncEnvelope] {
        let values = try context.fetch(FetchDescriptor<StoredSyncEnvelope>())
        guard values.count <= Self.maximumRecords,
              values.reduce(0, { $0 + $1.payload.count }) <= Self.maximumPayloadBytes else { throw SyncStoreError.corruptStore }
        return values
    }
    func decode(_ row: StoredSyncEnvelope) throws -> EncryptedSyncRecord {
        guard row.payload.count <= (SyncRecordCipher.maximumDocumentBytes + 28) * 2 else { throw SyncStoreError.corruptStore }
        let record = try JSONDecoder().decode(EncryptedSyncRecord.self, from: row.payload)
        guard record.isValid, record.version.profileID == row.profileID, record.version.revisionID == row.revisionID,
              record.spaceID == scope.spaceID else { throw SyncStoreError.corruptStore }
        return record
    }
    func checkpointRow() throws -> StoredSyncCheckpoint {
        guard let row = try context.fetch(FetchDescriptor<StoredSyncCheckpoint>()).first else { throw SyncStoreError.corruptStore }
        return row
    }
    func save() throws {
        do { try context.save() } catch { context.rollback(); throw SyncStoreError.corruptStore }
    }
}
