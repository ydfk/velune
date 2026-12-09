import CloudKit
import Foundation

// 一个实例只属于一次引擎会话。事件失败后不再推进令牌，重启从最后有效状态重放。
public actor CloudSyncEventGate {
    private let store: SyncOutboxStore
    private var halted = false
    public init(store: SyncOutboxStore) { self.store = store }

    public func receive(_ record: CKRecord) async throws {
        try ensureActive()
        do { try await store.stageCandidate(CloudRecordCodec.receive(record, spaceID: store.scope.spaceID)) }
        catch { halted = true; throw error }
    }
    public func conflict(_ record: CKRecord, localVersion: SyncRecordVersion) async throws {
        try ensureActive()
        do {
            let received = try CloudRecordCodec.receive(record, spaceID: store.scope.spaceID)
            guard received.encrypted.version == localVersion else { throw CloudRecordError.invalidHeader }
            try await store.stageCandidate(received, blocking: localVersion)
        } catch { halted = true; throw error }
    }
    public func uploaded(_ record: CKRecord) async throws {
        try ensureActive()
        do { try await store.recordUpload(CloudRecordCodec.receive(record, spaceID: store.scope.spaceID)) }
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
    private func ensureActive() throws { if halted { throw SyncStoreError.corruptStore } }
}
