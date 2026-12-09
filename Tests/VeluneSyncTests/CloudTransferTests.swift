import CloudKit
import CryptoKit
import Darwin
import Foundation
import SwiftData
import Testing
@testable import VeluneSync

struct CloudTransferTests {
    private let key = SymmetricKey(size: .bits256)
    private let keyID = UUID()
    private func root() -> URL { FileManager.default.temporaryDirectory.appendingPathComponent("velune-cloud-transfer-" + UUID().uuidString) }
    private func scope() -> SyncSpace { SyncSpace(accountRecordName: "synthetic-cloud-account", spaceID: UUID()) }
    private func sealed(_ scope: SyncSpace, version: SyncRecordVersion = SyncRecordVersion(profileID: UUID(), revisionID: UUID()), document: Data? = Data("private document".utf8)) throws -> EncryptedSyncRecord {
        try SyncRecordCipher.seal(document: document, version: version, spaceID: scope.spaceID, keyID: keyID, key: key)
    }
    private func prepared(_ encrypted: EncryptedSyncRecord, root: URL) throws -> PreparedCloudRecord {
        try CloudRecordCodec.prepare(encrypted, directory: root.appendingPathComponent("assets"))
    }

    @Test func assetRoundTripProtectsPayloadAndRestoresOnlySystemFields() throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let scope = scope()
        for document in [Data("private document".utf8), nil] {
            let original = try sealed(scope, document: document), prepared = try prepared(original, root: root)
            let received = try CloudRecordCodec.receive(prepared.record, spaceID: scope.spaceID)
            #expect(received.encrypted == original)
            #expect(try SyncRecordCipher.open(received.encrypted, spaceID: scope.spaceID, keyID: keyID, key: key) == document)
            #expect(try Data(contentsOf: prepared.assetURL) == original.sealedBytes)
            #expect(!prepared.record.allKeys().contains("name"))
            let restored = try CloudRecordCodec.restoreSystemFields(received.systemFields)
            #expect(restored.recordID == prepared.record.recordID)
            #expect(restored.recordType == CloudRecordCodec.recordType)
            #expect(restored["payload"] == nil)
            let permissions = try FileManager.default.attributesOfItem(atPath: prepared.assetURL.path)[.posixPermissions] as? NSNumber
            #expect(permissions?.intValue == 0o600)
        }
    }

    @Test func malformedHeaderWrongZoneAndChangedRecordIdentityAreRejected() throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let scope = scope(), envelope = try sealed(scope)
        let valid = try prepared(envelope, root: root)
        #expect(throws: CloudRecordError.invalidHeader) { try CloudRecordCodec.receive(valid.record, spaceID: UUID()) }
        valid.record["revision"] = UUID().uuidString.lowercased() as CKRecordValue
        #expect(throws: CloudRecordError.invalidHeader) { try CloudRecordCodec.receive(valid.record, spaceID: scope.spaceID) }
        let unknown = try prepared(envelope, root: root)
        unknown.record["schema"] = 2 as CKRecordValue
        #expect(throws: CloudRecordError.invalidHeader) { try CloudRecordCodec.receive(unknown.record, spaceID: scope.spaceID) }
        unknown.record["schema"] = 1 as CKRecordValue
        unknown.record["unexpectedSecret"] = "do not accept" as CKRecordValue
        #expect(throws: CloudRecordError.invalidHeader) { try CloudRecordCodec.receive(unknown.record, spaceID: scope.spaceID) }
    }

    @Test func symlinkFIFOAndOversizedAssetAreRejectedWithoutBlockingOrDeletingSource() throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let scope = scope(), prepared = try prepared(sealed(scope), root: root)
        let link = root.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: prepared.assetURL)
        prepared.record["payload"] = CKAsset(fileURL: link)
        #expect(throws: CloudRecordError.invalidAsset) { try CloudRecordCodec.receive(prepared.record, spaceID: scope.spaceID) }
        let fifo = root.appendingPathComponent("fifo")
        #expect(fifo.path.withCString { mkfifo($0, 0o600) } == 0)
        prepared.record["payload"] = CKAsset(fileURL: fifo)
        #expect(throws: CloudRecordError.invalidAsset) { try CloudRecordCodec.receive(prepared.record, spaceID: scope.spaceID) }
        let large = root.appendingPathComponent("large")
        #expect(FileManager.default.createFile(atPath: large.path, contents: Data()))
        let handle = try FileHandle(forWritingTo: large)
        try handle.truncate(atOffset: UInt64(SyncRecordCipher.maximumDocumentBytes + 29)); try handle.close()
        prepared.record["payload"] = CKAsset(fileURL: large)
        #expect(throws: CloudRecordError.oversizedAsset) { try CloudRecordCodec.receive(prepared.record, spaceID: scope.spaceID) }
        #expect(FileManager.default.fileExists(atPath: prepared.assetURL.path))
    }

    @Test func candidateIsDurableBeforeCheckpointAndFailedEventStopsTokenAdvancement() async throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let scope = scope(), store = try SyncOutboxStore(root: root, scope: scope), original = try sealed(scope)
        let gate = CloudSyncEventGate(store: store), asset = try prepared(original, root: root)
        try await gate.receive(asset.record)
        let oldState = Data("synthetic checkpoint one".utf8)
        try await gate.checkpointBytes(oldState)
        let reopened = try SyncOutboxStore(root: root, scope: scope)
        #expect(try await reopened.candidates().first?.received.encrypted == original)
        #expect(try await reopened.engineStateData() == oldState)
        asset.record["schema"] = 99 as CKRecordValue
        await #expect(throws: CloudRecordError.invalidHeader) { try await gate.receive(asset.record) }
        #expect(await gate.isHalted)
        await #expect(throws: SyncStoreError.corruptStore) { try await gate.checkpointBytes(Data("must not advance".utf8)) }
        #expect(try await store.engineStateData() == oldState)
        #expect(try await store.candidates().count == 1)
    }

    @Test func uploadReceiptSurvivesRestartAndOldUploadDoesNotConsumeNewOutboxVersion() async throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let scope = scope(), store = try SyncOutboxStore(root: root, scope: scope), first = try sealed(scope)
        try await store.enqueue(first)
        let second = try sealed(scope, version: SyncRecordVersion(profileID: first.version.profileID, revisionID: UUID()), document: nil)
        try await store.enqueue(second)
        let asset = try prepared(first, root: root), gate = CloudSyncEventGate(store: store)
        try await gate.uploaded(asset.record)
        let reopened = try SyncOutboxStore(root: root, scope: scope)
        #expect(try await reopened.pendingRecords() == [second])
        let receipt = try #require(await reopened.uploadReceipts().first)
        #expect(receipt.version == first.version)
        #expect(receipt.fingerprint == SyncRecordCipher.fingerprint(of: first))
        let wrong = SyncUploadReceipt(version: first.version, fingerprint: String(repeating: "0", count: 64))
        await #expect(throws: SyncStoreError.invalidRecord) { try await reopened.consumeUploadReceipt(wrong) }
        #expect(try await reopened.uploadReceipts() == [receipt])
        try await reopened.consumeUploadReceipt(receipt)
        #expect(try await reopened.uploadReceipts().isEmpty)
    }

    @Test func conflictsPreserveBothCiphertextsAndBlockOnlyTheCollidingVersion() async throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let scope = scope(), store = try SyncOutboxStore(root: root, scope: scope), local = try sealed(scope)
        let remote = try sealed(scope, version: local.version, document: Data("different remote document".utf8))
        let localAsset = try prepared(local, root: root), remoteAsset = try prepared(remote, root: root)
        try await store.enqueue(local)
        let gate = CloudSyncEventGate(store: store)
        try await gate.receive(localAsset.record)
        try await gate.conflict(remoteAsset.record, localVersion: local.version)
        try await gate.receive(remoteAsset.record)
        let reopened = try SyncOutboxStore(root: root, scope: scope)
        #expect(try await reopened.candidates().count == 2)
        #expect(try await reopened.pendingRecords() == [local])
        #expect(try await reopened.blockedVersions() == [local.version])
        let candidate = try #require(await reopened.candidates().first)
        await #expect(throws: SyncStoreError.invalidRecord) { try await reopened.consumeCandidate(id: candidate.id, expectedFingerprint: "wrong") }
        #expect(try await reopened.candidates().count == 2)
        try await reopened.consumeCandidate(id: candidate.id, expectedFingerprint: candidate.received.fingerprint)
        #expect(try await reopened.candidates().count == 1)
    }

    @Test func candidateBudgetFailurePreservesCheckpointAndQueuedCandidates() async throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let scope = scope(), store = try SyncOutboxStore(root: root, scope: scope)
        let state = Data("checkpoint before receiving candidates".utf8)
        try await store.checkpoint(serializationData: state, acknowledged: [])
        for _ in 0..<SyncOutboxStore.maximumCandidates {
            let item = try prepared(sealed(scope), root: root)
            try await store.stageCandidate(CloudRecordCodec.receive(item.record, spaceID: scope.spaceID))
        }
        let gate = CloudSyncEventGate(store: store), overflow = try prepared(sealed(scope), root: root)
        await #expect(throws: SyncStoreError.budgetExceeded) { try await gate.receive(overflow.record) }
        #expect(await gate.isHalted)
        await #expect(throws: SyncStoreError.corruptStore) { try await gate.checkpointBytes(Data("new state".utf8)) }
        #expect(try await store.candidates().count == SyncOutboxStore.maximumCandidates)
        #expect(try await store.engineStateData() == state)
    }

    @Test func receiptBudgetFailureDoesNotDiscardSuccessfulVersionAwaitingLocalConfirmation() async throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let scope = scope(), store = try SyncOutboxStore(root: root, scope: scope)
        for _ in 0..<SyncOutboxStore.maximumReceipts {
            let item = try prepared(sealed(scope), root: root)
            try await store.recordUpload(CloudRecordCodec.receive(item.record, spaceID: scope.spaceID))
        }
        let pending = try sealed(scope), asset = try prepared(pending, root: root)
        try await store.enqueue(pending)
        let gate = CloudSyncEventGate(store: store)
        await #expect(throws: SyncStoreError.budgetExceeded) { try await gate.uploaded(asset.record) }
        #expect(try await store.pendingRecords() == [pending])
        #expect(try await store.uploadReceipts().count == SyncOutboxStore.maximumReceipts)
        #expect(await gate.isHalted)
    }

    @Test func receivedUploadReceiptPreventsConcurrentReenqueueAndCipherReplacement() async throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let scope = scope(), store = try SyncOutboxStore(root: root, scope: scope), original = try sealed(scope)
        try await store.enqueue(original)
        let asset = try prepared(original, root: root)
        try await CloudSyncEventGate(store: store).uploaded(asset.record)
        try await store.enqueue(original)
        #expect(try await store.pendingRecords().isEmpty)
        let replacement = try sealed(scope, version: original.version)
        await #expect(throws: SyncStoreError.invalidRecord) { try await store.enqueue(replacement) }
        #expect(try await store.uploadReceipts().count == 1)
    }

    @Test func restoredPendingDatabaseStateCannotDeleteZonesOrWriteAnotherSpace() {
        let own = CloudRecordCodec.zoneID(spaceID: UUID()), other = CloudRecordCodec.zoneID(spaceID: UUID())
        let allowed = CKSyncEngine.PendingDatabaseChange.saveZone(CKRecordZone(zoneID: own))
        let foreign = CKSyncEngine.PendingDatabaseChange.saveZone(CKRecordZone(zoneID: other))
        let deleteOwn = CKSyncEngine.PendingDatabaseChange.deleteZone(own)
        let deleteOther = CKSyncEngine.PendingDatabaseChange.deleteZone(other)
        let unsafeChanges = CloudSyncPendingPolicy.unsafeDatabaseChanges([allowed, foreign, deleteOwn, deleteOther], zoneID: own)
        #expect(Set(unsafeChanges) == Set([foreign, deleteOwn, deleteOther]))
    }

    @Test func newCloudTablesMigrateWithoutLosingExistingOutboxOrCheckpoint() async throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let scope = scope(), original = try sealed(scope)
        let directory = root.appendingPathComponent(scope.accountDigest).appendingPathComponent(scope.spaceID.uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        do {
            let schema = Schema([StoredSyncEnvelope.self, StoredSyncCheckpoint.self])
            let container = try ModelContainer(for: schema, configurations: [ModelConfiguration(schema: schema, url: directory.appendingPathComponent("sync.sqlite"), cloudKitDatabase: .none)])
            let context = ModelContext(container); context.autosaveEnabled = false
            context.insert(StoredSyncEnvelope(record: original, payload: try JSONEncoder().encode(original)))
            let checkpoint = StoredSyncCheckpoint(scope: scope); checkpoint.engineState = Data("retained".utf8)
            context.insert(checkpoint); try context.save()
        }
        let migrated = try SyncOutboxStore(root: root, scope: scope)
        #expect(try await migrated.pendingRecords() == [original])
        #expect(try await migrated.engineStateData() == Data("retained".utf8))
        #expect(try await migrated.candidates().isEmpty)
        #expect(try await migrated.uploadReceipts().isEmpty)
    }
}
