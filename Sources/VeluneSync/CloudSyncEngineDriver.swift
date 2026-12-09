import CloudKit
import Foundation

public enum CloudSyncPhase: String, Sendable { case idle, starting, ready, syncing, stopping, stopped, failed }
public enum CloudSyncIssue: String, Error, Sendable {
    case accountUnavailable, accountChanged, storage, invalidRemote, conflict, quotaExceeded, transport, zoneRemoved, unexpectedDeletion
}
public struct CloudSyncDriverStatus: Sendable {
    public let phase: CloudSyncPhase
    public let issue: CloudSyncIssue?
}

// 初始化不访问云端。只有宿主完成同步同意与空间/密钥引导后，才显式调用 start。
public actor CloudSyncEngineDriver: CKSyncEngineDelegate {
    private let store: SyncOutboxStore
    private let stagingRoot: URL
    private let ingestor: (any SyncCandidateIngesting)?
    private var engine: CKSyncEngine?
    private var container: CKContainer?
    private var gate: CloudSyncEventGate?
    private var phase = CloudSyncPhase.idle
    private var issue: CloudSyncIssue?
    private var generation: UInt64 = 0
    private var starting = false
    private var stopping = false
    private var halted = false
    private var manualToken: UUID?
    private var activeEvents = 0
    private var drain: CheckedContinuation<Void, Never>?
    private var directory: URL?
    private var leases: [CKRecord.ID: PreparedCloudRecord] = [:]

    public init(store: SyncOutboxStore, stagingRoot: URL, ingestor: (any SyncCandidateIngesting)? = nil) {
        self.store = store; self.stagingRoot = stagingRoot; self.ingestor = ingestor
    }
    public func status() -> CloudSyncDriverStatus { CloudSyncDriverStatus(phase: phase, issue: issue) }

    public func start(container: CKContainer, createZone: Bool = false, automaticallySync: Bool = true) async throws {
        guard engine == nil, !starting, !stopping else { throw CloudSyncIssue.transport }
        starting = true; phase = .starting; issue = nil; halted = false
        generation &+= 1
        let token = generation
        defer { if generation == token { starting = false } }
        do {
            guard try await container.accountStatus() == .available else { throw CloudSyncIssue.accountUnavailable }
            let user = try await container.userRecordID()
            guard SyncSpace(accountRecordName: user.recordName, spaceID: store.scope.spaceID) == store.scope else { throw CloudSyncIssue.accountChanged }
            let serialization = try await store.restoreEngineState()
            if let serialization {
                // 自动同步前先用禁止传输的检查实例验证恢复状态，避免危险数据库待办抢先执行。
                var inspection = CKSyncEngine.Configuration(database: container.privateCloudDatabase,
                    stateSerialization: serialization, delegate: CloudSyncInspectionDelegate())
                inspection.automaticallySync = false
                let inspector = CKSyncEngine(inspection)
                let unsafeChanges = CloudSyncPendingPolicy.unsafeDatabaseChanges(inspector.state.pendingDatabaseChanges, zoneID: zoneID)
                let unsafeRecordChanges = inspector.state.pendingRecordZoneChanges.contains { change in
                    switch change {
                    case .saveRecord(let id): id.zoneID != zoneID
                    case .deleteRecord: true
                    @unknown default: true
                    }
                }
                await inspector.cancelOperations()
                guard unsafeChanges.isEmpty, !unsafeRecordChanges else { throw CloudSyncIssue.invalidRemote }
            }
            let records = try await store.pendingRecords()
            let blocked = Set(try await store.blockedVersions().map(\.storageKey))
            guard token == generation, !stopping else { throw CancellationError() }
            let gate = CloudSyncEventGate(store: store, ingestor: ingestor)
            let folder = stagingRoot.appendingPathComponent(UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            directory = folder; self.gate = gate
            var configuration = CKSyncEngine.Configuration(database: container.privateCloudDatabase, stateSerialization: serialization, delegate: self)
            configuration.automaticallySync = automaticallySync
            configuration.subscriptionID = "velune." + store.scope.spaceID.uuidString.lowercased()
            let engine = CKSyncEngine(configuration)
            self.engine = engine; self.container = container
            if createZone { engine.state.add(pendingDatabaseChanges: [.saveZone(CKRecordZone(zoneID: zoneID))]) }
            updatePending(engine, records: records.filter { !blocked.contains($0.version.storageKey) })
            phase = .ready
        } catch {
            if generation == token { phase = .failed; issue = classify(error); halted = true }
            throw error
        }
    }

    public func refreshPending() async throws {
        guard let engine, !halted, !stopping else { return }
        let records = try await store.pendingRecords()
        let blocked = Set(try await store.blockedVersions().map(\.storageKey))
        guard self.engine === engine, !halted, !stopping else { return }
        updatePending(engine, records: records.filter { !blocked.contains($0.version.storageKey) })
    }

    public func synchronizeNow() async throws {
        guard let engine, !halted, !stopping, manualToken == nil else { throw CloudSyncIssue.transport }
        let operation = UUID(); manualToken = operation; phase = .syncing; issue = nil
        defer { if manualToken == operation { manualToken = nil; if self.engine === engine, !halted { phase = .ready } } }
        do {
            try await engine.fetchChanges(CKSyncEngine.FetchChangesOptions(scope: .zoneIDs([zoneID])))
            guard self.engine === engine, !halted else { throw CancellationError() }
            try await refreshPending()
            try await engine.sendChanges(CKSyncEngine.SendChangesOptions(scope: .zoneIDs([zoneID])))
        } catch { if self.engine === engine { issue = classify(error) }; throw error }
    }

    public func stop() async {
        guard !stopping else { return }
        stopping = true; starting = false; manualToken = nil; generation &+= 1
        let engine = self.engine; self.engine = nil; container = nil
        let gate = self.gate; self.gate = nil
        let failed = halted
        phase = .stopping
        await gate?.halt()
        await engine?.cancelOperations()
        if activeEvents > 0 { await withCheckedContinuation { drain = $0 } }
        for lease in leases.values { removeLease(lease) }
        leases.removeAll()
        if let directory {
            do { try FileManager.default.removeItem(at: directory) } catch { issue = .storage }
        }
        directory = nil; stopping = false; phase = failed ? .failed : .stopped
    }

    public func handleEvent(_ event: CKSyncEngine.Event, syncEngine: CKSyncEngine) async {
        guard engine === syncEngine, let gate, !halted, !stopping else { return }
        activeEvents += 1
        defer { activeEvents -= 1; if activeEvents == 0 { drain?.resume(); drain = nil } }
        do {
            switch event {
            case .stateUpdate(let update): try await gate.checkpoint(update.stateSerialization)
            case .accountChange(let change):
                switch change.changeType {
                case .signIn(let user):
                    guard SyncSpace(accountRecordName: user.recordName, spaceID: store.scope.spaceID) == store.scope else { throw CloudSyncIssue.accountChanged }
                case .signOut, .switchAccounts: throw CloudSyncIssue.accountChanged
                @unknown default: throw CloudSyncIssue.accountChanged
                }
            case .fetchedDatabaseChanges(let changes):
                if changes.deletions.contains(where: { $0.zoneID == zoneID }) { throw CloudSyncIssue.zoneRemoved }
            case .fetchedRecordZoneChanges(let changes):
                if changes.deletions.contains(where: { $0.recordID.zoneID == zoneID }) { throw CloudSyncIssue.unexpectedDeletion }
                for change in changes.modifications { try await gate.receive(change.record) }
            case .sentRecordZoneChanges(let changes):
                for record in changes.savedRecords {
                    try await gate.uploaded(record)
                    if let lease = leases.removeValue(forKey: record.recordID) { removeLease(lease) }
                }
                for failure in changes.failedRecordSaves {
                    if failure.error.code == .serverRecordChanged, let server = failure.error.serverRecord,
                       let lease = leases[failure.record.recordID] {
                        let local = try CloudRecordCodec.receive(lease.record, spaceID: store.scope.spaceID)
                        let resolution = try await gate.resolveSaveConflict(server, sent: local.encrypted)
                        syncEngine.state.remove(pendingRecordZoneChanges: [.saveRecord(failure.record.recordID)])
                        if resolution == .blocked { issue = .conflict }
                        if let lease = leases.removeValue(forKey: failure.record.recordID) { removeLease(lease) }
                    } else { try handleServerError(failure.error) }
                }
                if !changes.deletedRecordIDs.isEmpty || !changes.failedRecordDeletes.isEmpty { throw CloudSyncIssue.unexpectedDeletion }
                try await refreshPending()
            case .sentDatabaseChanges(let changes):
                for failure in changes.failedZoneSaves { try handleServerError(failure.error) }
                if changes.deletedZoneIDs.contains(zoneID) { throw CloudSyncIssue.zoneRemoved }
            case .didFetchRecordZoneChanges(let result): if let error = result.error { try handleServerError(error) }
            case .didSendChanges:
                for lease in leases.values { removeLease(lease) }
                leases.removeAll()
            case .willFetchChanges, .willFetchRecordZoneChanges, .didFetchChanges, .willSendChanges: break
            @unknown default: throw CloudSyncIssue.invalidRemote
            }
        } catch { fail(error, engine: syncEngine, gate: gate) }
    }

    public func nextFetchChangesOptions(_ context: CKSyncEngine.FetchChangesContext, syncEngine: CKSyncEngine) async -> CKSyncEngine.FetchChangesOptions {
        CKSyncEngine.FetchChangesOptions(scope: .zoneIDs([zoneID]))
    }

    public func nextRecordZoneChangeBatch(_ context: CKSyncEngine.SendChangesContext, syncEngine: CKSyncEngine) async -> CKSyncEngine.RecordZoneChangeBatch? {
        guard engine === syncEngine, let gate, let directory, let container, !halted, !stopping else { return nil }
        do {
            let user = try await container.userRecordID()
            guard SyncSpace(accountRecordName: user.recordName, spaceID: store.scope.spaceID) == store.scope else { throw CloudSyncIssue.accountChanged }
            let records = try await store.pendingRecords()
            let blocked = Set(try await store.blockedVersions().map(\.storageKey))
            guard engine === syncEngine, !halted, !stopping else { return nil }
            let pending = Set(syncEngine.state.pendingRecordZoneChanges.compactMap { change -> CKRecord.ID? in
                if case .saveRecord(let id) = change, context.options.scope.contains(change), id.zoneID == zoneID { return id }
                return nil
            })
            var prepared: [CKRecord] = []
            for record in records where !blocked.contains(record.version.storageKey) {
                let id = CloudRecordCodec.recordID(version: record.version, spaceID: store.scope.spaceID)
                guard pending.contains(id) else { continue }
                if let lease = leases[id] { prepared.append(lease.record) }
                else {
                    let lease = try CloudRecordCodec.prepare(record, directory: directory)
                    leases[id] = lease; prepared.append(lease.record)
                }
                if prepared.count == 4 { break }
            }
            return prepared.isEmpty ? nil : CKSyncEngine.RecordZoneChangeBatch(recordsToSave: prepared)
        } catch { fail(error, engine: syncEngine, gate: gate); return nil }
    }

    private var zoneID: CKRecordZone.ID { CloudRecordCodec.zoneID(spaceID: store.scope.spaceID) }
    private func updatePending(_ engine: CKSyncEngine, records: [EncryptedSyncRecord]) {
        let ids = Set(records.map { CloudRecordCodec.recordID(version: $0.version, spaceID: store.scope.spaceID) })
        let obsolete = engine.state.pendingRecordZoneChanges.filter { change in
            if case .saveRecord(let id) = change { return !ids.contains(id) }
            return true
        }
        if !obsolete.isEmpty { engine.state.remove(pendingRecordZoneChanges: obsolete) }
        engine.state.add(pendingRecordZoneChanges: ids.map { .saveRecord($0) })
    }
    private func handleServerError(_ error: CKError) throws {
        switch error.code {
        case .zoneNotFound, .userDeletedZone: throw CloudSyncIssue.zoneRemoved
        case .notAuthenticated, .permissionFailure: throw CloudSyncIssue.accountUnavailable
        case .quotaExceeded: issue = .quotaExceeded
        case .invalidArguments, .serverRecordChanged: throw CloudSyncIssue.invalidRemote
        default: issue = .transport
        }
    }
    private func fail(_ error: any Error, engine: CKSyncEngine, gate: CloudSyncEventGate) {
        guard self.engine === engine else { return }
        halted = true; phase = .failed; issue = classify(error)
        // 退出事件回调后再取消操作，避免等待正在执行的事件导致死锁。
        Task { await gate.halt(); await self.stop() }
    }
    private func classify(_ error: any Error) -> CloudSyncIssue {
        if let issue = error as? CloudSyncIssue { return issue }
        if error is CloudRecordError { return .invalidRemote }
        if error is SyncStoreError || error is CocoaError { return .storage }
        if let error = error as? CKError {
            switch error.code {
            case .notAuthenticated, .permissionFailure: return .accountUnavailable
            case .zoneNotFound, .userDeletedZone: return .zoneRemoved
            case .quotaExceeded: return .quotaExceeded
            default: return .transport
            }
        }
        return .transport
    }
    private func removeLease(_ lease: PreparedCloudRecord) {
        do { try FileManager.default.removeItem(at: lease.assetURL) } catch { issue = .storage }
    }
}

// 恢复 SDK 状态也不能带入物理删除或其他空间的数据库操作。
enum CloudSyncPendingPolicy {
    static func unsafeDatabaseChanges(_ changes: [CKSyncEngine.PendingDatabaseChange], zoneID: CKRecordZone.ID) -> [CKSyncEngine.PendingDatabaseChange] {
        changes.filter { change in
            switch change {
            case .saveZone(let zone): zone.zoneID != zoneID
            case .deleteZone: true
            @unknown default: true
            }
        }
    }
}

private final class CloudSyncInspectionDelegate: CKSyncEngineDelegate {
    func handleEvent(_ event: CKSyncEngine.Event, syncEngine: CKSyncEngine) async {}
    func nextRecordZoneChangeBatch(_ context: CKSyncEngine.SendChangesContext, syncEngine: CKSyncEngine) async -> CKSyncEngine.RecordZoneChangeBatch? { nil }
    func nextFetchChangesOptions(_ context: CKSyncEngine.FetchChangesContext, syncEngine: CKSyncEngine) async -> CKSyncEngine.FetchChangesOptions {
        CKSyncEngine.FetchChangesOptions(scope: .zoneIDs([]))
    }
}
