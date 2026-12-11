import CloudKit
import CryptoKit
import Foundation
import Testing
@testable import VeluneSync

struct SyncQueueCatalogTests {
    private func root() -> URL { FileManager.default.temporaryDirectory.appendingPathComponent("velune-queue-catalog-" + UUID().uuidString) }
    private func record(space: SyncSpace, profile: UUID = UUID()) throws -> EncryptedSyncRecord {
        try SyncRecordCipher.seal(document: Data("synthetic opaque document".utf8), version: SyncRecordVersion(profileID: profile, revisionID: UUID()), spaceID: space.spaceID, keyID: UUID(), key: SymmetricKey(size: .bits256))
    }
    private func received(_ encrypted: EncryptedSyncRecord) throws -> ReceivedSyncRecord {
        let fields = CKRecord(recordType: CloudRecordCodec.recordType, recordID: CloudRecordCodec.recordID(version: encrypted.version, spaceID: encrypted.spaceID))
        return ReceivedSyncRecord(encrypted: encrypted, systemFields: try CloudRecordCodec.encodeSystemFields(fields))
    }
    @Test func missingRootRemainsAbsentAndDoesNotCreateStores() async throws {
        let url = root(); defer { try? FileManager.default.removeItem(at: url) }
        let scan = try await SyncQueueCatalog(root: url).scan()
        #expect(scan.entries.isEmpty && scan.isComplete)
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }
    @Test func readonlyScanCountsEveryRecordClassWithoutKeysOrAdvancingState() async throws {
        let url = root(); defer { try? FileManager.default.removeItem(at: url) }
        let a = SyncSpace(accountRecordName: "old-owner", spaceID: UUID()), b = SyncSpace(accountRecordName: "current-owner", spaceID: UUID())
        let store = try SyncOutboxStore(root: url, scope: a)
        _ = try SyncOutboxStore(root: url, scope: b)
        let pending = try record(space: a), uploaded = try record(space: a)
        try await store.enqueue(pending); try await store.enqueue(uploaded)
        let remote = try received(record(space: a))
        try await store.stageCandidate(remote, blocking: pending.version)
        try await store.recordUpload(received(uploaded))
        _ = try await store.checkpoint(serializationData: Data([1, 2, 3]), acknowledged: [])
        let beforePending = try await store.pendingRecords(), beforeReceipts = try await store.uploadReceipts()
        let beforeCandidates = try await store.candidates().map(\.id), beforeBlocked = try await store.blockedVersions()
        let scan = try await SyncQueueCatalog(root: url).scan()
        #expect(scan.isComplete && scan.entries.count == 2)
        let old = try #require(scan.entries.first { $0.scope == a }?.counts)
        #expect(old.queued == 1 && old.received == 1 && old.receipts == 1 && old.blocked == 1)
        #expect(old.payloadBytes > 0 && old.engineStateBytes == 3)
        #expect(try await store.pendingRecords() == beforePending)
        #expect(try await store.uploadReceipts() == beforeReceipts)
        #expect(try await store.candidates().map(\.id) == beforeCandidates)
        #expect(try await store.blockedVersions() == beforeBlocked)
        #expect(try await store.engineStateData() == Data([1, 2, 3]))
    }
    @Test func missingCorruptAndLinkedNamespacesRemainVisibleAsUnreadable() async throws {
        let url = root(); defer { try? FileManager.default.removeItem(at: url) }
        let healthy = SyncSpace(accountRecordName: "owner", spaceID: UUID())
        _ = try SyncOutboxStore(root: url, scope: healthy)
        let account = url.appendingPathComponent(healthy.accountDigest)
        let missing = account.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: missing, withIntermediateDirectories: true)
        let corrupt = account.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: corrupt, withIntermediateDirectories: true)
        try Data("not a database".utf8).write(to: corrupt.appendingPathComponent("sync.sqlite"))
        let linked = account.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createSymbolicLink(at: linked, withDestinationURL: account.appendingPathComponent(healthy.spaceID.uuidString))
        try FileManager.default.createDirectory(at: url.appendingPathComponent("unknown-format"), withIntermediateDirectories: true)
        let scan = try await SyncQueueCatalog(root: url).scan()
        #expect(!scan.isComplete && scan.entries.count == 4 && scan.unrecognizedEntries == 1)
        #expect(scan.entries.filter { $0.counts != nil }.count == 1)
        #expect(!FileManager.default.fileExists(atPath: missing.appendingPathComponent("sync.sqlite").path))
        #expect(try Data(contentsOf: corrupt.appendingPathComponent("sync.sqlite")) == Data("not a database".utf8))
    }
    @Test func wrongCheckpointCannotBeRelabeledAsAnotherSpace() async throws {
        let url = root(); defer { try? FileManager.default.removeItem(at: url) }
        let scope = SyncSpace(accountRecordName: "owner", spaceID: UUID())
        let store = try SyncOutboxStore(root: url, scope: scope)
        try await store.corruptCheckpointForInventoryTest()
        let scan = try await SyncQueueCatalog(root: url).scan()
        #expect(scan.entries.count == 1 && scan.entries[0].counts == nil && !scan.isComplete)
    }
    @Test func namespaceBudgetReportsTruncationWithoutCreatingMissingDatabases() async throws {
        let url = root(); defer { try? FileManager.default.removeItem(at: url) }
        let scope = SyncSpace(accountRecordName: "owner", spaceID: UUID())
        let account = url.appendingPathComponent(scope.accountDigest)
        for _ in 0...SyncQueueCatalog.maximumNamespaces {
            try FileManager.default.createDirectory(at: account.appendingPathComponent(UUID().uuidString), withIntermediateDirectories: true)
        }
        let scan = try await SyncQueueCatalog(root: url).scan()
        #expect(scan.entries.count == SyncQueueCatalog.maximumNamespaces && scan.truncated && !scan.isComplete)
        for directory in try FileManager.default.contentsOfDirectory(at: account, includingPropertiesForKeys: nil) {
            #expect(!FileManager.default.fileExists(atPath: directory.appendingPathComponent("sync.sqlite").path))
        }
    }
    @Test func rootSymlinkIsRejectedAndCancelledScanDoesNotCreateData() async throws {
        let url = root(), link = root(); defer { try? FileManager.default.removeItem(at: link); try? FileManager.default.removeItem(at: url) }
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: url)
        await #expect(throws: SyncStoreError.self) { try await SyncQueueCatalog(root: link).scan() }
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await SyncQueueCatalog(root: url).scan()
        }
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }
}

private extension SyncOutboxStore {
    func corruptCheckpointForInventoryTest() throws {
        try checkpointRow().spaceID = UUID(); try context.save()
    }
}
