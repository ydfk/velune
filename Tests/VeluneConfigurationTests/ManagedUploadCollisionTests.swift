import CloudKit
import Foundation
import Testing
@testable import VeluneConfiguration
@testable import VeluneSync

struct ManagedUploadCollisionTests {
    private func prepare(_ m: ManagerFixture) async throws -> (ProfileRecord, SyncUploadCollisionInput) {
        let profile = try await m.f.a.importLocal(name: "Local", content: m.f.yaml)
        _ = try await m.manager.inspect(); _ = try await m.manager.join(enrolling: [profile.id])
        let store = try #require(await m.control.store)
        let local = try #require(await store.pendingRecords().first)
        let old = try #require(LibraryRemoteHead.decode(local, opened: m.f.opened).document)
        let document = LibrarySyncDocument(schemaVersion: 1, profileID: old.profileID, name: "Cloud", source: .local,
            sourceRevisionID: old.sourceRevisionID, yaml: old.yaml, subscriptionURL: nil, order: old.order, collection: old.collection)
        let remote = try SyncRecordCipher.seal(document: JSONEncoder().encode(document), version: local.version,
            parentRevisionID: local.parentRevisionID, spaceID: local.spaceID, keyID: local.keyID, key: m.f.opened.key,
            clock: local.clock!.incrementing(replicaID: UUID()))
        let asset = try CloudRecordCodec.prepare(remote, directory: m.f.root.appendingPathComponent("collision"))
        try await CloudSyncEventGate(store: store).conflict(asset.record, localVersion: local.version)
        _ = try await m.manager.refresh()
        return (profile, try #require(await store.uploadCollisions().first))
    }
    @Test func explicitRecoveryStopsAndRestartsTransportAndCanCompleteNextUpload() async throws {
        let m = try ManagerFixture(); defer { m.f.remove() }
        let (profile, input) = try await prepare(m)
        #expect(await m.manager.state().collisions.first?.id == profile.id)
        let preview = try await m.manager.previewUploadCollision(profile.id)
        let result = try await m.manager.recoverUploadCollision(preview.token)
        #expect(result.phase == .enabled && result.blocked == 0 && result.queued == 1 && result.collisions.isEmpty)
        #expect(await m.control.starts == 2)
        #expect(await m.control.stops == 1)
        let synced = try await m.manager.synchronize()
        #expect(!synced.hasPendingWork && synced.issue == nil)
        let store = try #require(await m.control.store)
        #expect(try await store.candidates().allSatisfy { $0.received.encrypted.version != input.local.version })
        #expect(try await m.f.a.records().count == 2)
        _ = try await m.manager.disable()
    }
    @Test func staleConfirmationRestartsTransportWithoutDiscardingLocalEdit() async throws {
        let m = try ManagerFixture(); defer { m.f.remove() }
        let (profile, input) = try await prepare(m)
        let preview = try await m.manager.previewUploadCollision(profile.id)
        try await m.f.a.rename(profile.id, to: "Later edit")
        await #expect(throws: ProfileLibraryError.revisionConflict) { try await m.manager.recoverUploadCollision(preview.token) }
        #expect(await m.manager.state().issue == .stalePreview)
        let store = try #require(await m.control.store)
        #expect(try await store.pendingRecords() == [input.local])
        #expect(await m.control.starts == 2)
        #expect(try await m.f.a.records().first?.name == "Later edit")
        let fresh = try await m.manager.previewUploadCollision(profile.id)
        #expect(try await m.manager.recoverUploadCollision(fresh.token).blocked == 0)
        _ = try await m.manager.disable()
    }
    @Test func rejoiningDrainsRetirementBeforeTransportCanObservePendingUploads() async throws {
        let m = try ManagerFixture(); defer { m.f.remove() }
        let (profile, input) = try await prepare(m)
        let preview = try await m.f.a.uploadCollisionPreview(input, opened: m.f.opened)
        try await m.f.a.recoverUploadCollision(preview.token, input: input, opened: m.f.opened)
        _ = try await m.manager.disable()
        _ = try await m.manager.inspect()
        let result = try await m.manager.join(enrolling: [])
        let atStart = try #require(await m.control.startedWith.last)
        #expect(!atStart.contains(input.local.version))
        #expect(atStart.count == 1)
        #expect(result.blocked == 0 && result.queued == 1)
        #expect(try await m.f.a.records().first { $0.id == profile.id }?.name == "Local")
        _ = try await m.manager.disable()
    }

}
