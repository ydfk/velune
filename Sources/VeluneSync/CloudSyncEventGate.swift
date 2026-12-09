import CloudKit
import Foundation

public enum CloudSaveConflictResolution: Equatable, Sendable { case uploaded, blocked }

public protocol SyncCandidateIngesting: Sendable {
    func ingest(_ received: ReceivedSyncRecord, blocking: SyncRecordVersion?) async throws
}

// 一个实例只属于一次引擎会话。事件失败后不再推进令牌，重启从最后有效状态重放。
public actor CloudSyncEventGate {
    private let store: SyncOutboxStore
    private let ingestor: (any SyncCandidateIngesting)?
    private var halted = false
    public init(store: SyncOutboxStore, ingestor: (any SyncCandidateIngesting)? = nil) { self.store = store; self.ingestor = ingestor }

    public func receive(_ record: CKRecord) async throws {
        try ensureActive()
        do { try await stage(CloudRecordCodec.receive(record, spaceID: store.scope.spaceID), blocking: nil) }
        catch { halted = true; throw error }
    }
    public func conflict(_ record: CKRecord, localVersion: SyncRecordVersion) async throws {
        try ensureActive()
        do {
            let received = try CloudRecordCodec.receive(record, spaceID: store.scope.spaceID)
            guard received.encrypted.version == localVersion else { throw CloudRecordError.invalidHeader }
            try await stage(received, blocking: localVersion)
        } catch { halted = true; throw error }
    }
    // 云端已有完全相同的冻结密文时，说明之前的保存已成功，只需补记回执。
    public func resolveSaveConflict(_ record: CKRecord, sent: EncryptedSyncRecord) async throws -> CloudSaveConflictResolution {
        try ensureActive()
        do {
            guard sent.isValid, sent.spaceID == store.scope.spaceID else { throw SyncStoreError.invalidRecord }
            let received = try CloudRecordCodec.receive(record, spaceID: store.scope.spaceID)
            guard received.encrypted.version == sent.version else { throw CloudRecordError.invalidHeader }
            if received.encrypted == sent {
                try await recordUploaded(received)
                return .uploaded
            }
            try await stage(received, blocking: sent.version)
            return .blocked
        } catch { halted = true; throw error }
    }
    public func uploaded(_ record: CKRecord) async throws {
        try ensureActive()
        do {
            let received = try CloudRecordCodec.receive(record, spaceID: store.scope.spaceID)
            try await recordUploaded(received)
        }
        catch { halted = true; throw error }
    }
    public func checkpoint(_ state: CKSyncEngine.State.Serialization) async throws {
        try await checkpointBytes(JSONEncoder().encode(state))
    }
    func checkpointBytes(_ data: Data) async throws {
        try ensureActive()
        do { try await store.checkpoint(serializationData: data, acknowledged: []) }
        catch { halted = true; throw error }
    }
    public func halt() { halted = true }
    public var isHalted: Bool { halted }
    private func recordUploaded(_ received: ReceivedSyncRecord) async throws {
        try await store.recordUpload(received)
        if ingestor != nil { try await stage(received, blocking: nil) }
    }
    private func stage(_ received: ReceivedSyncRecord, blocking: SyncRecordVersion?) async throws {
        if let ingestor { try await ingestor.ingest(received, blocking: blocking) }
        else { try await store.stageCandidate(received, blocking: blocking) }
    }
    private func ensureActive() throws { if halted { throw SyncStoreError.corruptStore } }
}
