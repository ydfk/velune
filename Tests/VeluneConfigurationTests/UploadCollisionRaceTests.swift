import CloudKit
import Foundation
import Testing
@testable import VeluneConfiguration
@testable import VeluneSync

private actor RecoveryPausedValidator: ProfileValidating {
    private var armed = false
    private var continuation: CheckedContinuation<Void, Never>?
    private var waiter: CheckedContinuation<Void, Never>?
    func arm() { armed = true }
    func validate(_ content: Data) async {
        guard armed else { return }; armed = false
        await withCheckedContinuation { continuation = $0; waiter?.resume(); waiter = nil }
    }
    func wait() async { if continuation != nil { return }; await withCheckedContinuation { waiter = $0 } }
    func answer() { continuation?.resume(); continuation = nil }
}
private enum RecoveryInterruption: Sendable { case edit, disable, cancel }

struct UploadCollisionRaceTests {
    @Test(arguments: [RecoveryInterruption.edit, .disable, .cancel])
    fileprivate func validationCannotCommitAfterEditScopeChangeOrCancellation(interruption: RecoveryInterruption) async throws {
        let validator = RecoveryPausedValidator(), f = try InboundFixture(bValidator: validator)
        defer { f.remove() }
        let (profile, _) = try await f.seed()
        try await f.b.rename(profile.id, to: "Local edit")
        let outbound = try LibrarySyncCoordinator(library: f.b, store: f.bStore, opened: f.opened)
        _ = try await outbound.runOnce()
        let local = try #require(await f.bStore.pendingRecords().first)
        let old = try #require(LibraryRemoteHead.decode(local, opened: f.opened).document)
        let document = LibrarySyncDocument(schemaVersion: 1, profileID: old.profileID, name: "Cloud", source: .local,
            sourceRevisionID: old.sourceRevisionID, yaml: old.yaml, subscriptionURL: nil, order: old.order, collection: old.collection)
        let remote = try SyncRecordCipher.seal(document: JSONEncoder().encode(document), version: local.version,
            parentRevisionID: local.parentRevisionID, spaceID: local.spaceID, keyID: local.keyID, key: f.opened.key,
            clock: local.clock!.incrementing(replicaID: UUID()))
        let asset = try CloudRecordCodec.prepare(remote, directory: f.root.appendingPathComponent("collision"))
        try await CloudSyncEventGate(store: f.bStore).conflict(asset.record, localVersion: local.version)
        let input = try #require(await f.bStore.uploadCollisions().first)
        let preview = try await f.b.uploadCollisionPreview(input, opened: f.opened)
        await validator.arm()
        let work = Task { try await f.b.recoverUploadCollision(preview.token, input: input, opened: f.opened) }
        await validator.wait()
        switch interruption {
        case .edit: try await f.b.rename(profile.id, to: "Late edit")
        case .disable:
            let binding = try #require(await f.b.activeSyncBinding())
            try await f.b.disableSyncScope(expected: binding)
        case .cancel: work.cancel()
        }
        await validator.answer()
        switch interruption {
        case .edit: await #expect(throws: ProfileLibraryError.revisionConflict) { try await work.value }
        case .disable: await #expect(throws: LibrarySyncError.scopeDisabled) { try await work.value }
        case .cancel: await #expect(throws: CancellationError.self) { try await work.value }
        }
        #expect(try await f.b.records().count == 1)
        #expect(try await f.b.conflictRecoveries().isEmpty)
        #expect(try await f.bStore.pendingRecords() == [local])
    }
}
