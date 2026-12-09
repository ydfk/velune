import CloudKit
import CryptoKit
import Foundation
import Testing
@testable import VeluneSync

struct CloudReplayTests {
    private let key = SymmetricKey(data: Data(repeating: 7, count: 32))
    private let keyID = UUID()
    private func root() -> URL { FileManager.default.temporaryDirectory.appendingPathComponent("velune-cloud-replay-" + UUID().uuidString) }
    private func scope() -> SyncSpace { SyncSpace(accountRecordName: "synthetic-owner", spaceID: UUID()) }
    private func sealed(_ scope: SyncSpace, version: SyncRecordVersion = .init(profileID: UUID(), revisionID: UUID()),
        document: Data? = Data("document".utf8)) throws -> EncryptedSyncRecord {
        try SyncRecordCipher.seal(document: document, version: version, spaceID: scope.spaceID, keyID: keyID,
            key: key, clock: SyncCausalClock().incrementing(replicaID: UUID()))
    }
    private func asset(_ record: EncryptedSyncRecord, root: URL) throws -> PreparedCloudRecord {
        try CloudRecordCodec.prepare(record, directory: root.appendingPathComponent("assets"))
    }

    @Test(arguments: [false, true]) func lostReplyBecomesDurableReceiptIncludingTombstone(deleted: Bool) async throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let scope = scope(), store = try SyncOutboxStore(root: root, scope: scope)
        let sent = try sealed(scope, document: deleted ? nil : Data("document".utf8))
        try await store.enqueue(sent)
        let server = try asset(sent, root: root)
        let gate = CloudSyncEventGate(store: store)
        #expect(try await gate.resolveSaveConflict(server.record, sent: sent) == .uploaded)
        #expect(await !gate.isHalted)
        let reopened = try SyncOutboxStore(root: root, scope: scope)
        #expect(try await reopened.pendingRecords().isEmpty)
        #expect(try await reopened.blockedVersions().isEmpty)
        let receipts = try await reopened.uploadReceipts()
        #expect(receipts.count == 1 && receipts.first?.fingerprint == SyncRecordCipher.fingerprint(of: sent))
        #expect(try await gate.resolveSaveConflict(server.record, sent: sent) == .uploaded)
        #expect(try await store.uploadReceipts().count == 1)
    }

    @Test func sameVersionWithDifferentCiphertextRemainsBlocked() async throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let scope = scope(), store = try SyncOutboxStore(root: root, scope: scope)
        let sent = try sealed(scope), remote = try sealed(scope, version: sent.version)
        try await store.enqueue(sent)
        let server = try asset(remote, root: root), gate = CloudSyncEventGate(store: store)
        #expect(try await gate.resolveSaveConflict(server.record, sent: sent) == .blocked)
        #expect(try await store.pendingRecords() == [sent])
        #expect(try await store.uploadReceipts().isEmpty)
        #expect(try await store.blockedVersions() == [sent.version])
        #expect(try await store.candidates().first?.received.encrypted == remote)
        #expect(try await store.recoverIdenticalBlockedUploads() == 0)
    }

    @Test func wrongVersionHaltsGateWithoutAcknowledgingOrAdvancingCheckpoint() async throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let scope = scope(), store = try SyncOutboxStore(root: root, scope: scope), sent = try sealed(scope)
        try await store.enqueue(sent)
        let gate = CloudSyncEventGate(store: store), checkpoint = Data("before conflict".utf8)
        try await gate.checkpointBytes(checkpoint)
        let server = try asset(sealed(scope), root: root)
        await #expect(throws: CloudRecordError.invalidHeader) { try await gate.resolveSaveConflict(server.record, sent: sent) }
        #expect(await gate.isHalted)
        #expect(try await store.pendingRecords() == [sent])
        #expect(try await store.uploadReceipts().isEmpty)
        await #expect(throws: SyncStoreError.corruptStore) { try await gate.checkpointBytes(Data("invalid advance".utf8)) }
        #expect(try await store.engineStateData() == checkpoint)
    }

    @Test func oldReplyCannotConsumeNewerPendingVersion() async throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let scope = scope(), store = try SyncOutboxStore(root: root, scope: scope), sent = try sealed(scope)
        try await store.enqueue(sent)
        let newer = try sealed(scope, version: .init(profileID: sent.version.profileID, revisionID: UUID()), document: nil)
        try await store.enqueue(newer)
        let server = try asset(sent, root: root), gate = CloudSyncEventGate(store: store)
        #expect(try await gate.resolveSaveConflict(server.record, sent: sent) == .uploaded)
        #expect(try await store.pendingRecords() == [newer])
        #expect(try await store.uploadReceipts().first?.version == sent.version)
    }

    @Test func historicalIdenticalBlockRecoversAfterReopenWithoutDroppingOtherCollisions() async throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let scope = scope(), store = try SyncOutboxStore(root: root, scope: scope), sent = try sealed(scope)
        let other = try sealed(scope), collision = try sealed(scope, version: other.version)
        try await store.enqueue(sent); try await store.enqueue(other)
        let replay = try asset(sent, root: root), remote = try asset(collision, root: root)
        let gate = CloudSyncEventGate(store: store)
        try await gate.conflict(replay.record, localVersion: sent.version)
        try await gate.conflict(remote.record, localVersion: other.version)
        let reopened = try SyncOutboxStore(root: root, scope: scope)
        #expect(try await reopened.recoverIdenticalBlockedUploads() == 1)
        #expect(try await reopened.pendingRecords() == [other])
        #expect(try await reopened.blockedVersions() == [other.version])
        #expect(try await reopened.uploadReceipts().first?.version == sent.version)
        #expect(try await reopened.candidates().count == 2)
        #expect(try await reopened.recoverIdenticalBlockedUploads() == 0)
    }

    @Test func historicalMatchingCandidateCannotOverrideDifferentCipherEvidenceForSameVersion() async throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let scope = scope(), store = try SyncOutboxStore(root: root, scope: scope), sent = try sealed(scope)
        let different = try sealed(scope, version: sent.version)
        try await store.enqueue(sent)
        let own = try asset(sent, root: root), remote = try asset(different, root: root)
        let gate = CloudSyncEventGate(store: store)
        try await gate.receive(own.record)
        #expect(try await gate.resolveSaveConflict(remote.record, sent: sent) == .blocked)
        #expect(try await store.recoverIdenticalBlockedUploads() == 0)
        #expect(try await store.blockedVersions() == [sent.version])
        #expect(try await store.pendingRecords() == [sent])
        #expect(try await store.uploadReceipts().isEmpty)
        #expect(try await store.candidates().count == 2)
    }

    @Test func equalPayloadBytesWithChangedAuthenticatedHeaderNeverAcknowledge() async throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let scope = scope(), store = try SyncOutboxStore(root: root, scope: scope), sent = try sealed(scope)
        try await store.enqueue(sent)
        let changed = EncryptedSyncRecord(schemaVersion: sent.schemaVersion, spaceID: sent.spaceID, keyID: UUID(),
            version: sent.version, parentRevisionID: sent.parentRevisionID, deleted: sent.deleted, sealedBytes: sent.sealedBytes, clock: sent.clock)
        let server = try asset(changed, root: root), gate = CloudSyncEventGate(store: store)
        #expect(try await gate.resolveSaveConflict(server.record, sent: sent) == .blocked)
        #expect(try await store.uploadReceipts().isEmpty)
        #expect(try await store.pendingRecords() == [sent])
        #expect(try await store.recoverIdenticalBlockedUploads() == 0)
    }

    @Test func capturedCipherCannotAcknowledgeDifferentQueuedCipherForSameVersion() async throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let scope = scope(), store = try SyncOutboxStore(root: root, scope: scope), actual = try sealed(scope)
        let captured = try sealed(scope, version: actual.version)
        try await store.enqueue(actual)
        let server = try asset(captured, root: root), gate = CloudSyncEventGate(store: store)
        await #expect(throws: SyncStoreError.invalidRecord) { try await gate.resolveSaveConflict(server.record, sent: captured) }
        #expect(await gate.isHalted)
        #expect(try await store.pendingRecords() == [actual])
        #expect(try await store.uploadReceipts().isEmpty)
    }

    @Test func fullReceiptBudgetRetainsBlockedReplayAndCanResumeAfterSpaceIsFreed() async throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let scope = scope(), store = try SyncOutboxStore(root: root, scope: scope)
        for _ in 0..<SyncOutboxStore.maximumReceipts {
            let item = try asset(sealed(scope), root: root)
            try await store.recordUpload(CloudRecordCodec.receive(item.record, spaceID: scope.spaceID))
        }
        let sent = try sealed(scope), server = try asset(sent, root: root)
        try await store.enqueue(sent)
        let gate = CloudSyncEventGate(store: store)
        try await gate.conflict(server.record, localVersion: sent.version)
        await #expect(throws: SyncStoreError.budgetExceeded) { try await gate.resolveSaveConflict(server.record, sent: sent) }
        #expect(await gate.isHalted)
        #expect(try await store.pendingRecords() == [sent])
        #expect(try await store.blockedVersions() == [sent.version])
        let receipt = try #require(await store.uploadReceipts().first)
        try await store.consumeUploadReceipt(receipt)
        #expect(try await store.recoverIdenticalBlockedUploads() == 1)
        #expect(try await store.pendingRecords().isEmpty)
        #expect(try await store.blockedVersions().isEmpty)
    }
}
