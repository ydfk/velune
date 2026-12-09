import Foundation
import SwiftData

public struct SyncCandidate: Sendable {
    public let id: String
    public let received: ReceivedSyncRecord
    public let validationState: String?
}
public struct SyncUploadReceipt: Equatable, Sendable {
    public let version: SyncRecordVersion
    public let fingerprint: String
}

@Model final class StoredSyncCandidate {
    @Attribute(.unique) var candidateKey: String
    var payload: Data
    var systemFields: Data
    var validationState: String?
    init(key: String, payload: Data, systemFields: Data) { candidateKey = key; self.payload = payload; self.systemFields = systemFields }
}
@Model final class StoredSyncUploadReceipt {
    @Attribute(.unique) var versionKey: String
    var profileID: UUID
    var revisionID: UUID
    var fingerprint: String
    var systemFields: Data
    init(_ received: ReceivedSyncRecord) {
        let version = received.encrypted.version
        versionKey = version.storageKey; profileID = version.profileID; revisionID = version.revisionID
        fingerprint = received.fingerprint; systemFields = received.systemFields
    }
}
@Model final class StoredSyncBlockedVersion {
    @Attribute(.unique) var versionKey: String
    var profileID: UUID
    var revisionID: UUID
    init(_ version: SyncRecordVersion) { versionKey = version.storageKey; profileID = version.profileID; revisionID = version.revisionID }
}

extension SyncOutboxStore {
    public static let maximumCandidates = 256
    public static let maximumCandidateBytes = 128 * 1024 * 1024
    public static let maximumReceipts = 128

    public func candidates() throws -> [SyncCandidate] {
        try candidateRows().map { row in
            let record = try JSONDecoder().decode(EncryptedSyncRecord.self, from: row.payload)
            let received = ReceivedSyncRecord(encrypted: record, systemFields: row.systemFields)
            try validate(received)
            guard row.candidateKey == candidateKey(received) else { throw SyncStoreError.corruptStore }
            return SyncCandidate(id: row.candidateKey, received: received, validationState: row.validationState)
        }.sorted { $0.id < $1.id }
    }

    // 冲突版本与远端候选一起提交；不在收到网络事件时覆盖资料库。
    public func stageCandidate(_ received: ReceivedSyncRecord, blocking version: SyncRecordVersion? = nil) throws {
        try validate(received)
        let key = candidateKey(received), existing = try candidateRows()
        let payload = try JSONEncoder().encode(received.encrypted)
        let found = existing.first { $0.candidateKey == key }
        guard existing.count + (found == nil ? 1 : 0) <= Self.maximumCandidates,
              existing.reduce(0, { $0 + $1.payload.count }) + (found == nil ? payload.count : 0) <= Self.maximumCandidateBytes else { throw SyncStoreError.budgetExceeded }
        if let found {
            let stored = try JSONDecoder().decode(EncryptedSyncRecord.self, from: found.payload)
            guard stored == received.encrypted else { throw SyncStoreError.corruptStore }
        }
        let blocked = try blockedRows()
        if let version, !blocked.contains(where: { $0.versionKey == version.storageKey }), blocked.count >= Self.maximumRecords { throw SyncStoreError.budgetExceeded }
        if found == nil { context.insert(StoredSyncCandidate(key: key, payload: payload, systemFields: received.systemFields)) }
        if let version, !blocked.contains(where: { $0.versionKey == version.storageKey }) { context.insert(StoredSyncBlockedVersion(version)) }
        try save()
    }

    public func blockedVersions() throws -> [SyncRecordVersion] {
        try blockedRows().map { SyncRecordVersion(profileID: $0.profileID, revisionID: $0.revisionID) }
    }
    public func uploadReceipts() throws -> [SyncUploadReceipt] {
        try receiptRows().map { SyncUploadReceipt(version: SyncRecordVersion(profileID: $0.profileID, revisionID: $0.revisionID), fingerprint: $0.fingerprint) }
    }

    // 成功上传的实际版本先留回执，再条件移除发件箱；宿主重启后仍可确认资料库标记。
    public func recordUpload(_ received: ReceivedSyncRecord) throws {
        try validate(received)
        let version = received.encrypted.version, receipts = try receiptRows()
        let existing = receipts.first { $0.versionKey == version.storageKey }
        if let existing { guard existing.fingerprint == received.fingerprint else { throw SyncStoreError.invalidRecord } }
        else { guard receipts.count < Self.maximumReceipts else { throw SyncStoreError.budgetExceeded } }
        let pending = try rows().filter { $0.profileID == version.profileID && $0.revisionID == version.revisionID }
        for row in pending {
            guard try JSONDecoder().decode(EncryptedSyncRecord.self, from: row.payload) == received.encrypted else { throw SyncStoreError.invalidRecord }
        }
        let blocked = try blockedRows().filter { $0.versionKey == version.storageKey }
        if existing == nil { context.insert(StoredSyncUploadReceipt(received)) }
        for row in pending { context.delete(row) }
        for row in blocked { context.delete(row) }
        try save()
    }

    // 旧版本可能把丢回执的重放记成阻塞。候选来自已持久化的云端事件，
    // 只有完整密文与当前冻结待办一致才补回执；不同密文继续保留。
    @discardableResult
    public func recoverIdenticalBlockedUploads() throws -> Int {
        let blocked = Set(try blockedVersions().map(\.storageKey))
        guard !blocked.isEmpty else { return 0 }
        let pending = try pendingRecords(), candidates = try candidates()
        var recovered = 0
        for record in pending where blocked.contains(record.version.storageKey) {
            let versions = candidates.filter { $0.received.encrypted.version == record.version }
            // 只凭历史事件恢复时，存在任一不同密文就不能断定当前云端仍是本机版本。
            guard let candidate = versions.first, versions.allSatisfy({ $0.received.encrypted == record }) else { continue }
            try recordUpload(candidate.received)
            recovered += 1
        }
        return recovered
    }

    // 与 enqueue 同一 actor 内检查，防止上传回执到达与重新排队交错而重放已成功版本。
    func hasUploadReceipt(for record: EncryptedSyncRecord) throws -> Bool {
        guard let receipt = try receiptRows().first(where: { $0.versionKey == record.version.storageKey }) else { return false }
        guard receipt.fingerprint == SyncRecordCipher.fingerprint(of: record) else { throw SyncStoreError.invalidRecord }
        return true
    }

    public func consumeUploadReceipt(_ receipt: SyncUploadReceipt) throws {
        guard let row = try receiptRows().first(where: { $0.versionKey == receipt.version.storageKey }), row.fingerprint == receipt.fingerprint else { throw SyncStoreError.invalidRecord }
        context.delete(row); try save()
    }
    // 只有解密、校验和资料库提交成功后，调用者才可消费候选。
    public func consumeCandidate(id: String, expectedFingerprint: String) throws {
        guard let row = try candidateRows().first(where: { $0.candidateKey == id }),
              let candidate = try candidates().first(where: { $0.id == id }), candidate.received.fingerprint == expectedFingerprint else { throw SyncStoreError.invalidRecord }
        context.delete(row); try save()
    }

    func validate(_ received: ReceivedSyncRecord) throws {
        guard received.encrypted.isValid, received.encrypted.spaceID == scope.spaceID,
              !received.systemFields.isEmpty, received.systemFields.count <= CloudRecordCodec.maximumSystemFieldsBytes else { throw SyncStoreError.invalidRecord }
        let record = try CloudRecordCodec.restoreSystemFields(received.systemFields)
        guard record.recordType == CloudRecordCodec.recordType,
              record.recordID == CloudRecordCodec.recordID(version: received.encrypted.version, spaceID: scope.spaceID) else { throw SyncStoreError.wrongSpace }
    }
    func candidateKey(_ received: ReceivedSyncRecord) -> String { received.encrypted.version.storageKey + "." + received.fingerprint }
    func candidateRows() throws -> [StoredSyncCandidate] {
        let values = try context.fetch(FetchDescriptor<StoredSyncCandidate>())
        guard values.count <= Self.maximumCandidates,
              values.reduce(0, { $0 + $1.payload.count }) <= Self.maximumCandidateBytes,
              values.allSatisfy({ ($0.validationState == nil || ["validated", "applied"].contains($0.validationState!)) && $0.payload.count <= (SyncRecordCipher.maximumDocumentBytes + 28) * 2 && $0.systemFields.count <= CloudRecordCodec.maximumSystemFieldsBytes }) else { throw SyncStoreError.corruptStore }
        return values
    }
    private func receiptRows() throws -> [StoredSyncUploadReceipt] {
        let values = try context.fetch(FetchDescriptor<StoredSyncUploadReceipt>())
        guard values.count <= Self.maximumReceipts, values.allSatisfy({ $0.systemFields.count <= CloudRecordCodec.maximumSystemFieldsBytes }) else { throw SyncStoreError.corruptStore }
        for row in values {
            let version = SyncRecordVersion(profileID: row.profileID, revisionID: row.revisionID)
            let fields = try CloudRecordCodec.restoreSystemFields(row.systemFields)
            guard row.versionKey == version.storageKey, row.fingerprint.utf8.count == 64,
                  row.fingerprint.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
                  fields.recordType == CloudRecordCodec.recordType,
                  fields.recordID == CloudRecordCodec.recordID(version: version, spaceID: scope.spaceID) else { throw SyncStoreError.corruptStore }
        }
        return values
    }
    func blockedRows() throws -> [StoredSyncBlockedVersion] {
        let values = try context.fetch(FetchDescriptor<StoredSyncBlockedVersion>())
        guard values.count <= Self.maximumRecords, values.allSatisfy({ $0.versionKey == SyncRecordVersion(profileID: $0.profileID, revisionID: $0.revisionID).storageKey }) else { throw SyncStoreError.corruptStore }
        return values
    }
}
