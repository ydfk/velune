import Foundation
import Testing
@testable import VeluneConfiguration
@testable import VeluneSync

struct ConflictRecoveryTests {
    private func branches(_ f: InboundFixture) async throws -> (ProfileRecord, EncryptedSyncRecord, EncryptedSyncRecord) {
        let (profile, first) = try await f.seed()
        let a = try f.head(from: first, name: "Branch A", yaml: Data("rules: []\n# A\n".utf8))
        let b = try f.head(from: first, name: "Branch B", yaml: Data("rules: []\n# B\n".utf8))
        try await f.receive(a, store: f.bStore, inbound: f.bInbound); try await f.receive(b, store: f.bStore, inbound: f.bInbound)
        _ = try await f.bInbound.applyPending()
        return (profile, a, b)
    }
    @Test func previewAndRetentionKeepBothBodiesAndDoNotChangeSelectionOrOriginal() async throws {
        let f = try InboundFixture(); defer { f.remove() }
        let (profile, _, _) = try await branches(f)
        try await f.b.select(profile.id)
        let original = try await f.b.currentSyncDocument(for: profile.id)
        let summary = try #require(await f.b.conflictRecoveries().first)
        #expect(!summary.retained)
        let preview = try await f.b.conflictRecoveryPreview(summary.id)
        #expect(preview.copyYAML != preview.currentYAML)
        let copy = try await f.b.retainConflictRecovery(summary.token, name: "Recovered")
        #expect(copy.id == summary.id && copy.name == "Recovered")
        #expect(try await f.b.currentSyncDocument(for: profile.id) == original)
        #expect(try await f.b.selectedProfileID() == profile.id)
        #expect(try await f.b.conflictRecoveries().first?.retained == true)
        let marker = try await f.b.pendingSyncChanges().first { $0.profileID == copy.id }
        _ = try await f.b.retainConflictRecovery(summary.token, name: "Old retry must not rename")
        #expect(try await f.b.records().first { $0.id == copy.id }?.name == "Recovered")
        #expect(try await f.b.pendingSyncChanges().first { $0.profileID == copy.id } == marker)
        let reopened = try ProfileLibrary(root: f.root.appendingPathComponent("b"), secrets: f.bSecrets, fetcher: InboundFetcher(), validator: InboundValidator())
        #expect(try await reopened.conflictRecoveries().first?.retained == true)
        #expect(try await reopened.conflictRecoveryPreview(copy.id).copyYAML == preview.copyYAML)
    }
    @Test func staleNameAndCollectionTokensCannotOverwriteLaterUserChanges() async throws {
        let f = try InboundFixture(); defer { f.remove() }
        _ = try await branches(f)
        let summary = try #require(await f.b.conflictRecoveries().first)
        try await f.b.rename(summary.id, to: "Edited elsewhere")
        await #expect(throws: ProfileLibraryError.revisionConflict) { try await f.b.retainConflictRecovery(summary.token, name: "Stale") }
        let current = try #require(await f.b.conflictRecoveries().first)
        _ = try await f.b.updateNodeCollection(for: current.id, edit: .pin(PinnedNodeGroup(name: "Pinned", kind: "Selector"), enabled: true))
        await #expect(throws: ProfileLibraryError.revisionConflict) { try await f.b.retainConflictRecovery(current.token, name: "Stale") }
        #expect(try await f.b.records().first { $0.id == current.id }?.name == "Edited elsewhere")
    }
    @Test func promotedCopyArrivingBeforeOriginConflictKeepsPromotedContent() async throws {
        let f = try InboundFixture(); defer { f.remove() }
        let (_, a, b) = try await branches(f)
        let summary = try #require(await f.b.conflictRecoveries().first)
        _ = try await f.b.retainConflictRecovery(summary.token, name: "Promoted before origin")
        let promoted = try await f.flush(f.b, f.bStore, f.bInbound)
        #expect(promoted.version.profileID == summary.id)
        try await f.receive(promoted, store: f.aStore, inbound: f.aInbound)
        _ = try await f.aInbound.applyPending()
        try await f.receive(a, store: f.aStore, inbound: f.aInbound); try await f.receive(b, store: f.aStore, inbound: f.aInbound)
        _ = try await f.aInbound.applyPending()
        #expect(try await f.a.records().count == 2)
        #expect(try await f.a.records().first { $0.id == summary.id }?.name == "Promoted before origin")
        #expect(try await f.a.conflictRecoveries().first?.retained == true)
        #expect(try await f.a.syncWorkProfileIDs(f.opened).isEmpty)
    }
    @Test func copyTombstoneArrivingBeforeOriginDoesNotResurrectRecovery() async throws {
        let f = try InboundFixture(); defer { f.remove() }
        let (_, a, b) = try await branches(f)
        let summary = try #require(await f.b.conflictRecoveries().first)
        _ = try await f.b.remove(summary.id)
        let deletion = try await f.flush(f.b, f.bStore, f.bInbound)
        #expect(deletion.deleted && deletion.version.profileID == summary.id)
        let c = try ProfileLibrary(root: f.root.appendingPathComponent("c"), secrets: InboundSecrets(), fetcher: InboundFetcher(), validator: InboundValidator())
        try await c.enableSyncScope(f.opened, enrolling: [])
        let store = try SyncOutboxStore(root: f.root.appendingPathComponent("cs"), scope: f.opened.descriptor.scope)
        let inbound = try LibraryInboundCoordinator(library: c, store: store, opened: f.opened)
        try await f.receive(deletion, store: store, inbound: inbound); _ = try await inbound.applyPending()
        try await f.receive(a, store: store, inbound: inbound); try await f.receive(b, store: store, inbound: inbound)
        _ = try await inbound.applyPending()
        #expect(try await c.records().count == 1)
        #expect(try await c.records().allSatisfy { $0.id != summary.id })
        #expect(try await c.conflictRecoveries().isEmpty)
        #expect(try await c.syncMembership(for: summary.id)?.acknowledgedTombstone == true)
    }
    @Test func originalNameAndCollectionChangesInvalidateComparisonWithoutChangingCopyToken() async throws {
        let f = try InboundFixture(); defer { f.remove() }
        let (profile, _, _) = try await branches(f)
        let before = try #require(await f.b.conflictRecoveries().first)
        try await f.b.rename(profile.id, to: "Renamed current")
        let renamed = try #require(await f.b.conflictRecoveries().first)
        #expect(renamed != before && renamed.token == before.token)
        _ = try await f.b.updateNodeCollection(for: profile.id, edit: .sort(group: "Choice", order: .name))
        let reordered = try #require(await f.b.conflictRecoveries().first)
        #expect(reordered != renamed && reordered.token == before.token)
        #expect(try await f.b.conflictRecoveryPreview(before.id).currentCollection?.sortOrders["Choice"] == .name)
    }
    @Test func unreadableOriginalDoesNotPreventPreviewingHealthyRecovery() async throws {
        let f = try InboundFixture(); defer { f.remove() }
        let (profile, _, _) = try await branches(f)
        let summary = try #require(await f.b.conflictRecoveries().first)
        let current = try #require(await f.b.records().first { $0.id == profile.id })
        let path = f.root.appendingPathComponent("b/profile-content/\(profile.id.uuidString)/\(current.revisionID.uuidString).yaml")
        try Data("corrupt".utf8).write(to: path)
        let preview = try await f.b.conflictRecoveryPreview(summary.id)
        #expect(preview.currentReadFailed && !preview.copyYAML.isEmpty)
        _ = try await f.b.retainConflictRecovery(summary.token, name: "Healthy retained copy")
        #expect(try await f.b.records().first { $0.id == summary.id }?.name == "Healthy retained copy")
    }
}
