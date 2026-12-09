import CloudKit
import CryptoKit
import Foundation
import Testing
@testable import VeluneSync

struct SyncValidatedFrontierTests {
    private let key = SymmetricKey(size: .bits256)
    private let keyID = UUID()
    private func record(scope: SyncSpace, profile: UUID, clock: SyncCausalClock, body: Data = Data("valid".utf8)) throws -> EncryptedSyncRecord {
        try SyncRecordCipher.seal(document: body, version: SyncRecordVersion(profileID: profile, revisionID: UUID()),
            spaceID: scope.spaceID, keyID: keyID, key: key, clock: clock)
    }
    private func receive(_ record: EncryptedSyncRecord, root: URL) throws -> ReceivedSyncRecord {
        let asset = try CloudRecordCodec.prepare(record, directory: root.appendingPathComponent("assets"))
        defer { try? FileManager.default.removeItem(at: asset.assetURL) }
        return try CloudRecordCodec.receive(asset.record, spaceID: record.spaceID)
    }
    private func stage(_ record: EncryptedSyncRecord, store: SyncOutboxStore, root: URL) async throws {
        try await store.stageValidatedCandidate(receive(record, root: root), keyID: keyID, key: key) { _ in }
    }
    @Test func causalReplacementFitsFullBudgetButUnrelatedRecordDoesNotEvictAnything() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let scope = SyncSpace(accountRecordName: "synthetic", spaceID: UUID()), profile = UUID(), replica = UUID()
        let store = try SyncOutboxStore(root: root, scope: scope)
        let clock = try SyncCausalClock().incrementing(replicaID: replica), first = try record(scope: scope, profile: profile, clock: clock)
        try await stage(first, store: store, root: root)
        for _ in 1..<SyncOutboxStore.maximumCandidates {
            let other = try record(scope: scope, profile: UUID(), clock: clock)
            try await stage(other, store: store, root: root)
        }
        let next = try record(scope: scope, profile: profile, clock: clock.incrementing(replicaID: replica))
        try await stage(next, store: store, root: root)
        #expect(try await store.candidates().count == SyncOutboxStore.maximumCandidates)
        #expect(try await store.candidates().filter { $0.received.encrypted.version.profileID == profile }.map { $0.received.encrypted } == [next])
        let unrelated = try record(scope: scope, profile: UUID(), clock: clock)
        await #expect(throws: SyncStoreError.budgetExceeded) { try await stage(unrelated, store: store, root: root) }
        #expect(try await store.candidates().count == SyncOutboxStore.maximumCandidates)
    }
    @Test func opaqueClockCannotPruneValidatedBodyAndAppliedHeadSurvivesReopen() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let scope = SyncSpace(accountRecordName: "synthetic", spaceID: UUID()), profile = UUID(), replica = UUID()
        let store = try SyncOutboxStore(root: root, scope: scope)
        let clock = try SyncCausalClock().incrementing(replicaID: replica)
        let first = try record(scope: scope, profile: profile, clock: clock)
        try await stage(first, store: store, root: root)
        try await store.markCandidatesApplied(store.candidates())
        let future = try record(scope: scope, profile: profile, clock: clock.incrementing(replicaID: replica))
        try await store.stageCandidate(receive(future, root: root))
        try await stage(first, store: store, root: root)
        #expect(try await store.candidates().count == 2)
        #expect(try await store.pendingValidatedFrontiers().isEmpty)
        let reopened = try SyncOutboxStore(root: root, scope: scope)
        #expect(try await reopened.candidates().filter { $0.validationState == "applied" }.map { $0.received.encrypted } == [first])
        try await stage(future, store: reopened, root: root)
        #expect(try await reopened.candidates().count == 1)
        #expect(try await reopened.pendingValidatedFrontiers().count == 1)
    }
    @Test func equalCountersWithDistinctVersionsRemainConflicts() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let scope = SyncSpace(accountRecordName: "synthetic", spaceID: UUID()), profile = UUID()
        let store = try SyncOutboxStore(root: root, scope: scope)
        let clock = try SyncCausalClock().incrementing(replicaID: UUID())
        let a = try record(scope: scope, profile: profile, clock: clock), b = try record(scope: scope, profile: profile, clock: clock, body: Data("other".utf8))
        try await stage(a, store: store, root: root); try await stage(b, store: store, root: root)
        #expect(try await store.candidates().count == 2)
        #expect(try await store.pendingValidatedFrontiers().first?.count == 2)
    }
}
