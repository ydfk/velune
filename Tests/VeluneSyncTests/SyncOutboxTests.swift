import CryptoKit
import Foundation
import SwiftData
import Testing
@testable import VeluneSync

struct SyncOutboxTests {
    private let key = SymmetricKey(size: .bits256)
    private let keyID = UUID()
    private func root() -> URL { FileManager.default.temporaryDirectory.appendingPathComponent("velune-outbox-" + UUID().uuidString) }
    private func record(space: SyncSpace, profileID: UUID = UUID(), revisionID: UUID = UUID(), document: Data? = Data("private-body".utf8)) throws -> EncryptedSyncRecord {
        try SyncRecordCipher.seal(document: document, version: SyncRecordVersion(profileID: profileID, revisionID: revisionID), spaceID: space.spaceID, keyID: keyID, key: key)
    }

    @Test func encryptedDocumentsAndTombstonesAuthenticateEveryHeaderField() throws {
        let scope = SyncSpace(accountRecordName: "synthetic-account", spaceID: UUID())
        let original = try record(space: scope)
        let opened = try SyncRecordCipher.open(original, spaceID: scope.spaceID, keyID: keyID, key: key)
        #expect(opened == Data("private-body".utf8))
        #expect(try record(space: scope, profileID: original.version.profileID, revisionID: original.version.revisionID).sealedBytes != original.sealedBytes)
        let deleted = try record(space: scope, document: nil)
        #expect(try SyncRecordCipher.open(deleted, spaceID: scope.spaceID, keyID: keyID, key: key) == nil)
        for field in ["spaceID", "keyID", "parentRevisionID", "deleted", "profileID", "revisionID"] {
            var json = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(original)) as? [String: Any])
            if field == "deleted" { json[field] = true }
            else if field == "profileID" || field == "revisionID" {
                var version = json["version"] as! [String: Any]; version[field] = UUID().uuidString; json["version"] = version
            } else { json[field] = UUID().uuidString }
            let changed = try JSONDecoder().decode(EncryptedSyncRecord.self, from: JSONSerialization.data(withJSONObject: json))
            #expect(throws: (any Error).self) { try SyncRecordCipher.open(changed, spaceID: scope.spaceID, keyID: keyID, key: key) }
        }
        #expect(throws: SyncPayloadError.oversizedPayload) {
            try record(space: scope, document: Data(repeating: 1, count: SyncRecordCipher.maximumDocumentBytes + 1))
        }
        #expect(throws: (any Error).self) {
            try SyncRecordCipher.open(original, spaceID: scope.spaceID, keyID: keyID, key: SymmetricKey(size: .bits256))
        }
    }

    @Test func maximumDocumentRoundTripsAndDamagedOrUnknownEnvelopeIsRejected() throws {
        let scope = SyncSpace(accountRecordName: "size-account", spaceID: UUID())
        let document = Data(repeating: 7, count: SyncRecordCipher.maximumDocumentBytes)
        let original = try record(space: scope, document: document)
        #expect(try SyncRecordCipher.open(original, spaceID: scope.spaceID, keyID: keyID, key: key) == document)
        var bytes = original.sealedBytes; bytes[bytes.count - 1] ^= 1
        let damaged = EncryptedSyncRecord(schemaVersion: 1, spaceID: original.spaceID, keyID: keyID,
            version: original.version, parentRevisionID: nil, deleted: false, sealedBytes: bytes)
        #expect(throws: (any Error).self) { try SyncRecordCipher.open(damaged, spaceID: scope.spaceID, keyID: keyID, key: key) }
        let unknown = EncryptedSyncRecord(schemaVersion: 99, spaceID: original.spaceID, keyID: keyID,
            version: original.version, parentRevisionID: nil, deleted: false, sealedBytes: original.sealedBytes)
        #expect(throws: SyncPayloadError.unsupportedSchema) { try SyncRecordCipher.open(unknown, spaceID: scope.spaceID, keyID: keyID, key: key) }
    }

    @Test func reopeningCoalescingAndLateAcknowledgementPreserveLatestVersion() async throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let scope = SyncSpace(accountRecordName: "synthetic-account", spaceID: UUID()), profileID = UUID()
        let store = try SyncOutboxStore(root: root, scope: scope), first = try record(space: scope, profileID: profileID)
        try await store.enqueue(first)
        try await store.enqueue(first)
        let reencrypted = try record(space: scope, profileID: profileID, revisionID: first.version.revisionID)
        await #expect(throws: SyncStoreError.invalidRecord) { try await store.enqueue(reencrypted) }
        let second = try record(space: scope, profileID: profileID, document: nil)
        try await store.enqueue(second)
        #expect(try await store.acknowledge([first.version]) == 0)
        let reopened = try SyncOutboxStore(root: root, scope: scope)
        #expect(try await reopened.pendingRecords() == [second])
        #expect(try await reopened.acknowledge([second.version, second.version]) == 1)
        #expect(try await reopened.pendingRecords().isEmpty)
    }

    @Test func accountAndSpaceIsolationRejectMisdirectedRecord() async throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let id = UUID(), firstScope = SyncSpace(accountRecordName: "account-A", spaceID: id)
        let secondScope = SyncSpace(accountRecordName: "account-B", spaceID: UUID())
        let first = try SyncOutboxStore(root: root, scope: firstScope), second = try SyncOutboxStore(root: root, scope: secondScope)
        let original = try record(space: firstScope)
        try await first.enqueue(original)
        await #expect(throws: SyncStoreError.wrongSpace) { try await second.enqueue(original) }
        #expect(try await second.pendingRecords().isEmpty)
        #expect(try await first.pendingRecords() == [original])
        #expect(firstScope.accountDigest != secondScope.accountDigest)
        #expect(!firstScope.accountDigest.contains("account-A"))
    }

    @Test func checkpointAndAcknowledgementCommitTogetherAndOversizeDoesNotRemoveWork() async throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let scope = SyncSpace(accountRecordName: "checkpoint-account", spaceID: UUID())
        let store = try SyncOutboxStore(root: root, scope: scope), queued = try record(space: scope)
        try await store.enqueue(queued)
        let state = Data("synthetic opaque checkpoint bytes".utf8)
        #expect(try await store.checkpoint(serializationData: state, acknowledged: []) == 0)
        await #expect(throws: SyncStoreError.budgetExceeded) {
            try await store.checkpoint(serializationData: Data(repeating: 0, count: SyncOutboxStore.maximumEngineStateBytes + 1), acknowledged: [queued.version])
        }
        #expect(try await store.pendingRecords() == [queued])
        #expect(try await store.engineStateData() == state)
        let reopened = try SyncOutboxStore(root: root, scope: scope)
        #expect(try await reopened.engineStateData() == state)
        // 不把任意字节冒充 CKSyncEngine 状态，也不在解码失败时静默清空。
        await #expect(throws: (any Error).self) { try await reopened.restoreEngineState() }
        #expect(try await reopened.pendingRecords() == [queued])
        #expect(try await reopened.checkpoint(serializationData: nil, acknowledged: [queued.version]) == 1)
        #expect(try await reopened.engineStateData() == nil)
    }

    @Test func queueBudgetRejectsNewItemWithoutLosingPreviouslyQueuedRecords() async throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let scope = SyncSpace(accountRecordName: "budget-account", spaceID: UUID())
        let store = try SyncOutboxStore(root: root, scope: scope)
        for _ in 0..<SyncOutboxStore.maximumRecords { try await store.enqueue(record(space: scope)) }
        let previous = try await store.pendingRecords()
        await #expect(throws: SyncStoreError.budgetExceeded) { try await store.enqueue(record(space: scope)) }
        #expect(try await store.pendingRecords() == previous)
        let replacement = try record(space: scope, profileID: previous[0].version.profileID, document: nil)
        try await store.enqueue(replacement)
        #expect(try await store.pendingRecords().count == SyncOutboxStore.maximumRecords)
    }

    @Test func copiedDatabaseCannotBeOpenedAsDifferentAccount() async throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let first = SyncSpace(accountRecordName: "account-A", spaceID: UUID())
        let store = try SyncOutboxStore(root: root, scope: first)
        try await store.enqueue(record(space: first))
        let second = SyncSpace(accountRecordName: "account-B", spaceID: first.spaceID)
        let original = root.appendingPathComponent(first.accountDigest).appendingPathComponent(first.spaceID.uuidString)
        let target = root.appendingPathComponent(second.accountDigest).appendingPathComponent(second.spaceID.uuidString)
        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: original, to: target)
        #expect(throws: SyncStoreError.wrongSpace) { try SyncOutboxStore(root: root, scope: second) }
    }
}
