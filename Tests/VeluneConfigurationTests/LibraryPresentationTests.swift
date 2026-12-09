import Foundation
import Testing
@testable import VeluneConfiguration
@testable import VeluneSync

@MainActor struct LibraryPresentationTests {
    @Test func remoteCollectionsRefreshWithoutYAMLChangeAndRunningSnapshotSurvivesUpdateAndDelete() async throws {
        let f = try InboundFixture(); defer { f.remove() }
        let (profile, first) = try await f.seed()
        try await f.b.select(profile.id)
        let root = f.root.appendingPathComponent("running"), snapshots = SnapshotStore(container: f.root.appendingPathComponent("running"))
        let snapshot = RuntimeSnapshot(profileID: profile.id, yaml: f.yaml, sourceRevisionID: profile.revisionID)
        try await snapshots.saveCandidate(snapshot); try await snapshots.activate(snapshot.revisionID)
        let baseline = try SnapshotReader.activeConfiguration(in: root)
        let controller = NodeCollectionController(); controller.attach(f.b); await controller.bind(profile.id)
        let original = try await f.b.currentSyncDocument(for: profile.id)
        let favorite = NodeFavorite(group: "Choice", node: "B", kind: "Direct")
        let collection = try original.collection.applying(.favorite(favorite, enabled: true))
        let document = LibrarySyncDocument(schemaVersion: 1, profileID: profile.id, name: original.name, source: .local,
            sourceRevisionID: original.sourceRevisionID, yaml: original.yaml, subscriptionURL: nil, order: original.order, collection: collection)
        let record = try SyncRecordCipher.seal(document: JSONEncoder().encode(document), version: SyncRecordVersion(profileID: profile.id, revisionID: UUID()),
            parentRevisionID: first.version.revisionID, spaceID: f.opened.descriptor.spaceID, keyID: f.opened.descriptor.keyID, key: f.opened.key,
            clock: first.clock!.incrementing(replicaID: UUID()))
        try await f.receive(record, store: f.bStore, inbound: f.bInbound); _ = try await f.bInbound.applyPending()
        #expect(controller.snapshot?.favorites.isEmpty == true)
        await controller.refresh()
        #expect(controller.snapshot?.favorites == [favorite])
        #expect(try await f.b.records().first?.revisionID == profile.revisionID)
        #expect(try RunningProfileLibraryState.evaluate(profileID: profile.id, sourceRevisionID: profile.revisionID, profiles: await f.b.records()) == .unchanged)
        let update = try f.head(from: record, yaml: Data("rules: []\n# changed\n".utf8))
        try await f.receive(update, store: f.bStore, inbound: f.bInbound); _ = try await f.bInbound.applyPending()
        let records = try await f.b.records()
        #expect(RunningProfileLibraryState.evaluate(profileID: profile.id, sourceRevisionID: profile.revisionID, profiles: records) == .updated(profileID: profile.id, name: "Remote"))
        let deletion = try f.head(from: update, deleting: true)
        try await f.receive(deletion, store: f.bStore, inbound: f.bInbound); _ = try await f.bInbound.applyPending()
        await controller.refresh()
        #expect(controller.snapshot == nil && !controller.canEdit)
        #expect(try await f.b.selectedProfileID() == nil)
        #expect(try RunningProfileLibraryState.evaluate(profileID: profile.id, sourceRevisionID: profile.revisionID, profiles: await f.b.records()) == .removed(profileID: profile.id))
        #expect(try SnapshotReader.activeConfiguration(in: root) == baseline)
    }
    @Test func unknownLegacySourceAndUnrelatedSelectionDoNotInventUpdateNotice() {
        let id = UUID(), revision = UUID()
        let profiles = [ProfileRecord(id: id, name: "Running", source: .local, revisionID: revision, updatedAt: Date(), order: 0, usage: nil)]
        #expect(RunningProfileLibraryState.evaluate(profileID: id, sourceRevisionID: revision, profiles: [], libraryAvailable: false) == .unchanged)
        #expect(RunningProfileLibraryState.evaluate(profileID: nil, sourceRevisionID: UUID(), profiles: profiles) == .unchanged)
        #expect(RunningProfileLibraryState.evaluate(profileID: id, sourceRevisionID: nil, profiles: profiles) == .unchanged)
        #expect(RunningProfileLibraryState.evaluate(profileID: id, sourceRevisionID: revision, profiles: profiles) == .unchanged)
    }
}
