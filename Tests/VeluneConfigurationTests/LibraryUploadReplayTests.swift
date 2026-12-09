import CloudKit
import Foundation
import Testing
@testable import VeluneConfiguration
@testable import VeluneSync

struct LibraryUploadReplayTests {
    @Test func lostUploadReplyUnfreezesParentAndQueuesLaterEdit() async throws {
        let f = try InboundFixture(); defer { f.remove() }
        let (profile, _) = try await f.seed()
        try await f.a.select(profile.id)
        try await f.a.rename(profile.id, to: "Frozen version")
        let outbound = try LibrarySyncCoordinator(library: f.a, store: f.aStore, opened: f.opened)
        _ = try await outbound.runOnce()
        let frozen = try #require(await f.aStore.pendingRecords().first)
        let server = try CloudRecordCodec.prepare(frozen, directory: f.root.appendingPathComponent("replay"))
        try await f.a.rename(profile.id, to: "Latest edit")
        let gate = CloudSyncEventGate(store: f.aStore, ingestor: f.aInbound)
        #expect(try await gate.resolveSaveConflict(server.record, sent: frozen) == .uploaded)
        let report = try await outbound.runOnce()
        #expect(report.outboundRecords == 1 && report.unmatchedReceipts == 0)
        let child = try #require(await f.aStore.pendingRecords().first)
        #expect(child.parentRevisionID == frozen.version.revisionID)
        #expect(child.clock?.relation(to: frozen.clock!) == .succeeds)
        #expect(try await f.a.records().first?.name == "Latest edit")
        #expect(try await f.a.selectedProfileID() == profile.id)
        _ = try await f.aInbound.applyPending()
        #expect(try await f.a.records().first?.name == "Latest edit")
        let last = try await f.flush(f.a, f.aStore, f.aInbound)
        #expect(last == child)
        #expect(try await f.a.preparedSyncExports(f.opened).isEmpty)
        #expect(try await f.aStore.blockedVersions().isEmpty)
        #expect(try await f.a.pendingSyncChanges().isEmpty)
    }

    @Test func coordinatorRepairsHistoricalExactBlockBeforeSendingLaterTombstone() async throws {
        let f = try InboundFixture(); defer { f.remove() }
        let (profile, _) = try await f.seed()
        try await f.a.rename(profile.id, to: "Saved but not confirmed")
        let outbound = try LibrarySyncCoordinator(library: f.a, store: f.aStore, opened: f.opened)
        _ = try await outbound.runOnce()
        let frozen = try #require(await f.aStore.pendingRecords().first)
        let server = try CloudRecordCodec.prepare(frozen, directory: f.root.appendingPathComponent("replay"))
        try await CloudSyncEventGate(store: f.aStore, ingestor: f.aInbound).conflict(server.record, localVersion: frozen.version)
        #expect(try await f.aStore.blockedVersions() == [frozen.version])
        _ = try await f.a.remove(profile.id)
        let report = try await outbound.runOnce()
        #expect(report.unmatchedReceipts == 0)
        let tombstone = try #require(await f.aStore.pendingRecords().first)
        #expect(tombstone.deleted)
        #expect(tombstone.parentRevisionID == frozen.version.revisionID)
        #expect(try await f.aStore.blockedVersions().isEmpty)
        #expect(try await f.aStore.uploadReceipts().isEmpty)
        _ = try await f.flush(f.a, f.aStore, f.aInbound)
        #expect(try await f.a.records().isEmpty)
        #expect(try await f.a.pendingSyncChanges().isEmpty)
        #expect(try await f.a.preparedSyncExports(f.opened).isEmpty)
    }
}
