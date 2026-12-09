import CloudKit
import Foundation
import Testing
@testable import VeluneConfiguration
@testable import VeluneSync

struct UploadCollisionRecoveryTests {
    private func collision(_ f: InboundFixture, profile: ProfileRecord, name: String = "Cloud variant", invalid: Bool = false) async throws -> SyncUploadCollisionInput {
        let outbound = try LibrarySyncCoordinator(library: f.a, store: f.aStore, opened: f.opened)
        _ = try await outbound.runOnce()
        let frozen = try #require(await f.aStore.pendingRecords().first)
        let old = try #require(LibraryRemoteHead.decode(frozen, opened: f.opened).document)
        let document = LibrarySyncDocument(schemaVersion: 1, profileID: profile.id, name: name, source: old.source,
            sourceRevisionID: invalid ? UUID() : old.sourceRevisionID, yaml: invalid ? Data("invalid".utf8) : old.yaml,
            subscriptionURL: old.subscriptionURL, order: old.order, collection: old.collection)
        let remote = try SyncRecordCipher.seal(document: JSONEncoder().encode(document), version: frozen.version,
            parentRevisionID: frozen.parentRevisionID, spaceID: f.opened.descriptor.spaceID,
            keyID: f.opened.descriptor.keyID, key: f.opened.key, clock: frozen.clock!.incrementing(replicaID: UUID()))
        let asset = try CloudRecordCodec.prepare(remote, directory: f.root.appendingPathComponent("collision"))
        try await CloudSyncEventGate(store: f.aStore).conflict(asset.record, localVersion: frozen.version)
        return try #require(await f.aStore.uploadCollisions().first)
    }

    @Test func recoveryPreservesCurrentAndBothHistoricalContentsThenContinuesWithNewVersion() async throws {
        let f = try InboundFixture(); defer { f.remove() }
        let (profile, _) = try await f.seed()
        try await f.a.select(profile.id)
        try await f.a.rename(profile.id, to: "Frozen local")
        let input = try await collision(f, profile: profile)
        try await f.a.rename(profile.id, to: "Latest local")
        let preview = try await f.a.uploadCollisionPreview(input, opened: f.opened)
        try await f.a.recoverUploadCollision(preview.token, input: input, opened: f.opened)
        let profiles = try await f.a.records()
        #expect(profiles.count == 3)
        #expect(profiles.first { $0.id == profile.id }?.name == "Latest local")
        #expect(profiles.contains { $0.name.hasPrefix("Cloud variant") })
        #expect(profiles.contains { $0.name.hasPrefix("Frozen local") })
        #expect(try await f.a.selectedProfileID() == profile.id)
        #expect(try await f.a.preparedSyncExports(f.opened).first?.retired == true)
        #expect(try await f.aStore.blockedVersions().count == 1)
        let outbound = try LibrarySyncCoordinator(library: f.a, store: f.aStore, opened: f.opened)
        _ = try await outbound.runOnce()
        let next = try #require(await f.aStore.pendingRecords().first)
        #expect(next.version != input.local.version)
        #expect(next.parentRevisionID == input.local.version.revisionID)
        #expect(next.clock?.relation(to: input.local.clock!) == .succeeds)
        #expect(next.clock?.relation(to: input.remote[0].clock!) == .succeeds)
        #expect(try await f.aStore.blockedVersions().isEmpty)
        #expect(try await f.a.conflictRecoveries().count == 2)
        let synced = try await f.flush(f.a, f.aStore, f.aInbound)
        try await f.receive(synced, store: f.bStore, inbound: f.bInbound)
        _ = try await f.bInbound.applyPending()
        #expect(try await f.b.records().first?.name == "Latest local")
        #expect(try await f.a.pendingSyncChanges().isEmpty)
    }

    @Test func unchangedLocalContentOnlyCreatesCloudCopyAndRetryCannotDuplicateIt() async throws {
        let f = try InboundFixture(); defer { f.remove() }
        let (profile, _) = try await f.seed()
        try await f.a.rename(profile.id, to: "Local")
        let input = try await collision(f, profile: profile), preview = try await f.a.uploadCollisionPreview(input, opened: f.opened)
        try await f.a.recoverUploadCollision(preview.token, input: input, opened: f.opened)
        await #expect(throws: ProfileLibraryError.revisionConflict) { try await f.a.recoverUploadCollision(preview.token, input: input, opened: f.opened) }
        #expect(try await f.a.records().count == 2)
        #expect(try await f.a.pendingSyncChanges().count == 1)
    }

    @Test func stalePreviewCannotDiscardLaterEditOrRetireFrozenUpload() async throws {
        let f = try InboundFixture(); defer { f.remove() }
        let (profile, _) = try await f.seed()
        try await f.a.rename(profile.id, to: "Local")
        let input = try await collision(f, profile: profile), preview = try await f.a.uploadCollisionPreview(input, opened: f.opened)
        try await f.a.rename(profile.id, to: "Later")
        await #expect(throws: ProfileLibraryError.revisionConflict) { try await f.a.recoverUploadCollision(preview.token, input: input, opened: f.opened) }
        #expect(try await f.a.records().count == 1)
        #expect(try await f.a.preparedSyncExports(f.opened).first?.retired == false)
        #expect(try await f.aStore.pendingRecords() == [input.local])
    }

    @Test func invalidCoreContentDoesNotSaveCopiesOrRetirementIntent() async throws {
        let f = try InboundFixture(); defer { f.remove() }
        let (profile, _) = try await f.seed()
        try await f.a.rename(profile.id, to: "Local")
        let input = try await collision(f, profile: profile, invalid: true), preview = try await f.a.uploadCollisionPreview(input, opened: f.opened)
        await #expect(throws: ProfileLibraryError.invalidContent) { try await f.a.recoverUploadCollision(preview.token, input: input, opened: f.opened) }
        #expect(try await f.a.records().count == 1)
        #expect(try await f.a.conflictRecoveries().isEmpty)
        #expect(try await f.a.preparedSyncExports(f.opened).first?.retired == false)
    }

    @Test func deletionStaysDeletedWhileFrozenAndCloudDocumentsRemainRecoverable() async throws {
        let f = try InboundFixture(); defer { f.remove() }
        let (profile, _) = try await f.seed()
        try await f.a.rename(profile.id, to: "Frozen")
        let input = try await collision(f, profile: profile)
        _ = try await f.a.remove(profile.id)
        let preview = try await f.a.uploadCollisionPreview(input, opened: f.opened)
        #expect(preview.current == nil)
        try await f.a.recoverUploadCollision(preview.token, input: input, opened: f.opened)
        let outbound = try LibrarySyncCoordinator(library: f.a, store: f.aStore, opened: f.opened)
        _ = try await outbound.runOnce()
        #expect(try await f.aStore.pendingRecords().first?.deleted == true)
        #expect(try await f.a.records().allSatisfy { $0.id != profile.id })
        #expect(try await f.a.conflictRecoveries().count == 2)
        #expect(try await f.a.selectedProfileID() == nil)
    }

    @Test(arguments: [false, true]) func restartDrainsRetirementBeforeFreezingReplacement(outboxAlreadyCleaned: Bool) async throws {
        let f = try InboundFixture(); defer { f.remove() }
        let (profile, _) = try await f.seed()
        try await f.a.rename(profile.id, to: "Local")
        let input = try await collision(f, profile: profile), preview = try await f.a.uploadCollisionPreview(input, opened: f.opened)
        try await f.a.recoverUploadCollision(preview.token, input: input, opened: f.opened)
        if outboxAlreadyCleaned { try await f.aStore.retireUpload(input.local) }
        let library = try ProfileLibrary(root: f.root.appendingPathComponent("a"), secrets: InboundSecrets(), fetcher: InboundFetcher(), validator: InboundValidator())
        let store = try SyncOutboxStore(root: f.root.appendingPathComponent("as"), scope: f.opened.descriptor.scope)
        let outbound = try LibrarySyncCoordinator(library: library, store: store, opened: f.opened)
        _ = try await outbound.runOnce()
        #expect(try await store.blockedVersions().isEmpty)
        let next = try #require(await store.pendingRecords().first)
        #expect(next.version != input.local.version)
        #expect(try await library.preparedSyncExports(f.opened).allSatisfy { !$0.retired })
        #expect(try await library.records().count == 2)
        #expect(try await store.candidates().contains { $0.received.encrypted == input.remote.first })
    }
}
