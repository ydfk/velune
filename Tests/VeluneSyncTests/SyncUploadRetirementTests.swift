import CloudKit
import CryptoKit
import Foundation
import Testing
@testable import VeluneSync

struct SyncUploadRetirementTests {
    @Test func retirementKeepsNewerPendingAndAllCandidateEvidence() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let scope = SyncSpace(accountRecordName: "retirement-owner", spaceID: UUID()), key = SymmetricKey(size: .bits256), keyID = UUID()
        let version = SyncRecordVersion(profileID: UUID(), revisionID: UUID())
        let old = try SyncRecordCipher.seal(document: Data("old".utf8), version: version, spaceID: scope.spaceID, keyID: keyID, key: key)
        let store = try SyncOutboxStore(root: root, scope: scope)
        try await store.enqueue(old)
        let asset = try CloudRecordCodec.prepare(old, directory: root.appendingPathComponent("assets"))
        try await CloudSyncEventGate(store: store).conflict(asset.record, localVersion: version)
        let newer = try SyncRecordCipher.seal(document: nil, version: .init(profileID: version.profileID, revisionID: UUID()), spaceID: scope.spaceID, keyID: keyID, key: key)
        try await store.enqueue(newer)
        try await store.retireUpload(old)
        #expect(try await store.pendingRecords() == [newer])
        #expect(try await store.blockedVersions().isEmpty)
        #expect(try await store.candidates().count == 1)
        try await store.retireUpload(old)
        #expect(try await store.pendingRecords() == [newer])
        let wrong = try SyncRecordCipher.seal(document: Data("different".utf8), version: newer.version, spaceID: scope.spaceID, keyID: keyID, key: key)
        await #expect(throws: SyncStoreError.invalidRecord) { try await store.retireUpload(wrong) }
        #expect(try await store.pendingRecords() == [newer])
    }
}
