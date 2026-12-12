import CloudKit
import CryptoKit
import Foundation
import Testing
@testable import VeluneConfiguration
@testable import VeluneSync

private actor InboundSuspension: ProfileValidating, BackupProfileValidating {
    private var suspended = false
    private var pending: CheckedContinuation<Void, Never>?
    private var entered: CheckedContinuation<Void, Never>?
    func arm() { suspended = true }
    func validate(_ content: Data) async {
        if !suspended { return }
        suspended = false
        await withCheckedContinuation { pending = $0; entered?.resume(); entered = nil }
    }
    func validateForBackupRestore(_ content: Data) async -> BackupValidationResult { await validate(content); return .needsResources }
    func wait() async { if pending != nil { return }; await withCheckedContinuation { entered = $0 } }
    func answer() { pending?.resume(); pending = nil }
}

private actor InboundPausedFetcher: SubscriptionFetching {
    private var pending: CheckedContinuation<DownloadedSubscription, Never>?
    private var entered: CheckedContinuation<Void, Never>?
    func fetch(_ url: URL, etag: String?) async -> DownloadedSubscription {
        await withCheckedContinuation { pending = $0; entered?.resume(); entered = nil }
    }
    func wait() async { if pending != nil { return }; await withCheckedContinuation { entered = $0 } }
    func answer() { pending?.resume(returning: DownloadedSubscription(content: Data("rules: []\n# old download\n".utf8))); pending = nil }
}

struct LibraryInboundRecoveryTests {
    @Test func applyCommitBeforeCandidateAcknowledgementRecoversWithoutDuplicatingCopy() async throws {
        let f = try InboundFixture(); defer { f.remove() }
        let (profile, first) = try await f.seed()
        let a = try f.head(from: first, name: "One"), b = try f.head(from: first, name: "Two")
        try await f.receive(a, store: f.bStore, inbound: f.bInbound); try await f.receive(b, store: f.bStore, inbound: f.bInbound)
        let frontier = try #require(await f.bStore.pendingValidatedFrontiers().first)
        #expect(try await f.b.applyRemoteSyncFrontier(frontier.map { $0.received.encrypted }, opened: f.opened) == .applied(conflictCopies: 1))
        let before = try await f.b.records()
        let reopened = try ProfileLibrary(root: f.root.appendingPathComponent("b"), secrets: f.bSecrets, fetcher: InboundFetcher(), validator: InboundValidator())
        let reopenedStore = try SyncOutboxStore(root: f.root.appendingPathComponent("bs"), scope: f.opened.descriptor.scope)
        let coordinator = try LibraryInboundCoordinator(library: reopened, store: reopenedStore, opened: f.opened)
        #expect(try await coordinator.applyPending().conflictCopies == 0)
        #expect(try await reopened.records().map(\.id) == before.map(\.id))
        #expect(try await reopened.records().count == 2)
        #expect(try await reopened.syncMembership(for: profile.id)?.acknowledgedRevisionID != first.version.revisionID)
        #expect(try await coordinator.applyPending().appliedProfiles == 0)
    }

    @Test func scopeSwitchDuringCoreValidationCannotApplyOldAccount() async throws {
        let validator = InboundSuspension(), f = try InboundFixture(bValidator: validator); defer { f.remove() }
        let (profile, first) = try await f.seed()
        let next = try f.head(from: first)
        try await f.receive(next, store: f.bStore, inbound: f.bInbound)
        await validator.arm()
        let applying = Task { try await f.bInbound.applyPending() }
        await validator.wait()
        let binding = try #require(await f.b.activeSyncBinding())
        try await f.b.disableSyncScope(expected: binding)
        await validator.answer()
        await #expect(throws: LibrarySyncError.scopeDisabled) { try await applying.value }
        #expect(try await f.b.records().first { $0.id == profile.id }?.name == "Initial")
        #expect(try await f.bStore.pendingValidatedFrontiers().count == 1)
    }

    @Test func editDuringCoreValidationDefersInsteadOfOverwritingUserChange() async throws {
        let validator = InboundSuspension(), f = try InboundFixture(bValidator: validator); defer { f.remove() }
        let (profile, first) = try await f.seed()
        try await f.receive(f.head(from: first), store: f.bStore, inbound: f.bInbound)
        await validator.arm()
        let applying = Task { try await f.bInbound.applyPending() }
        await validator.wait()
        try await f.b.rename(profile.id, to: "Typed while validating")
        await validator.answer()
        #expect(try await applying.value.deferredProfiles == 1)
        #expect(try await f.b.records().first?.name == "Typed while validating")
    }

    @Test func replicaMarkerSurvivesReopenAndRotatesWhenRestoredDatabaseHasNoMarker() async throws {
        let f = try InboundFixture(); defer { f.remove() }
        let (profile, first) = try await f.seed()
        let binding = try #require(await f.a.activeSyncBinding())
        let initialID = try await f.a.syncReplicaID(binding)
        #expect(try await f.a.syncReplicaID(binding) == initialID)
        let folder = f.root.appendingPathComponent("a/sync-replicas")
        #expect(try folder.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)
        try FileManager.default.removeItem(at: folder)
        try await f.a.rename(profile.id, to: "Restored device")
        let prepared = try #require(await f.a.prepareSyncExport(for: profile.id, opened: f.opened))
        let rotated = try await f.a.syncReplicaID(binding)
        #expect(initialID != rotated)
        #expect(prepared.encrypted.clock?.components[initialID.uuidString.lowercased()] == first.clock?.components[initialID.uuidString.lowercased()])
        #expect(prepared.encrypted.clock?.components[rotated.uuidString.lowercased()] == 1)
        #expect(prepared.encrypted.clock?.relation(to: first.clock!) == .succeeds)
    }

    @Test func lateKeyValidationRestoresDurableOpaqueCandidateAfterRestart() async throws {
        let f = try InboundFixture(); defer { f.remove() }
        let (_, first) = try await f.seed()
        let next = try f.head(from: first, name: "After key arrived")
        let asset = try CloudRecordCodec.prepare(next, directory: f.root.appendingPathComponent("assets"))
        try await CloudSyncEventGate(store: f.bStore).receive(asset.record)
        let reopened = try SyncOutboxStore(root: f.root.appendingPathComponent("bs"), scope: f.opened.descriptor.scope)
        let coordinator = try LibraryInboundCoordinator(library: f.b, store: reopened, opened: f.opened)
        #expect(try await coordinator.applyPending().appliedProfiles == 0)
        #expect(try await coordinator.validatePendingCandidates() == 1)
        #expect(try await coordinator.applyPending().appliedProfiles == 1)
        #expect(try await f.b.records().first?.name == "After key arrived")
    }

    @Test func causalRestoreCancelsOldDirectoryRemovalAndNeverDeletesNewCredential() async throws {
        let f = try InboundFixture(); defer { f.remove() }
        let (profile, first) = try await f.seed(subscription: true)
        f.bSecrets.setRemovalFailure(true)
        #expect(try await f.b.remove(profile.id) == false)
        let tombstone = try await f.flush(f.b, f.bStore, f.bInbound)
        let source = URL(string: "https://fixture.invalid/restored?token=synthetic")!
        let restored = try f.head(from: first, name: "Explicit restore", url: source,
            clock: tombstone.clock!.incrementing(replicaID: UUID()))
        try await f.receive(restored, store: f.bStore, inbound: f.bInbound)
        #expect(try await f.bInbound.applyPending().appliedProfiles == 1)
        #expect(try await f.b.content(for: profile.id) == f.yaml)
        #expect(try await f.b.currentSyncDocument(for: profile.id).subscriptionURL == source)
        #expect(f.bSecrets.count == 2)
        f.bSecrets.setRemovalFailure(false)
        #expect(try await f.b.retryRemovalCleanup())
        #expect(f.bSecrets.count == 1)
        #expect(try await f.b.content(for: profile.id) == f.yaml)
        #expect(try await f.b.currentSyncDocument(for: profile.id).subscriptionURL == source)
    }

    @Test func oldSubscriptionDownloadCannotOverwriteNewRemoteSourceWithSameRawRevision() async throws {
        let fetcher = InboundPausedFetcher(), f = try InboundFixture(bFetcher: fetcher); defer { f.remove() }
        let (profile, first) = try await f.seed(subscription: true)
        let downloading = Task { try await f.b.updateSubscription(profile.id) }
        await fetcher.wait()
        let source = URL(string: "https://fixture.invalid/new-source?token=synthetic")!
        try await f.receive(f.head(from: first, name: "Remote source changed", url: source), store: f.bStore, inbound: f.bInbound)
        #expect(try await f.bInbound.applyPending().appliedProfiles == 1)
        await fetcher.answer()
        await #expect(throws: ProfileLibraryError.revisionConflict) { try await downloading.value }
        let current = try await f.b.currentSyncDocument(for: profile.id)
        #expect(current.name == "Remote source changed")
        #expect(current.yaml == f.yaml)
        #expect(current.subscriptionURL == source)
        #expect(current.sourceRevisionID == profile.revisionID)
    }

    @Test func heldEditCannotOverwriteRemoteSourceKindWithSameRawRevision() async throws {
        for deferred in [false, true] {
            let validator = InboundSuspension(), f = try InboundFixture(bValidator: validator); defer { f.remove() }
            let (profile, first) = try await f.seed()
            await validator.arm()
            let editing = Task {
                try await f.b.editLocal(profile.id, content: f.yaml + Data("# local edit\n".utf8),
                                        expectedRevisionID: profile.revisionID, allowUnpreparedResources: deferred)
            }
            await validator.wait()
            let source = URL(string: "https://fixture.invalid/synthetic-source")!
            try await f.receive(f.head(from: first, url: source), store: f.bStore, inbound: f.bInbound)
            #expect(try await f.bInbound.applyPending().appliedProfiles == 1)
            let changes = try await f.b.pendingSyncChanges()
            await validator.answer()
            await #expect(throws: ProfileLibraryError.revisionConflict) { try await editing.value }
            let current = try await f.b.currentSyncDocument(for: profile.id)
            #expect(current.source == .subscription && current.sourceRevisionID == profile.revisionID)
            #expect(current.yaml == f.yaml && current.subscriptionURL == source)
            #expect(try await f.b.pendingSyncChanges() == changes)
        }
    }

    @Test func legacyRemoteRequiresExplicitMigrationAndCannotReplaceCurrentProfile() async throws {
        let f = try InboundFixture(); defer { f.remove() }
        let (_, first) = try await f.seed()
        let body = try SyncRecordCipher.open(first, spaceID: f.opened.descriptor.spaceID, keyID: f.opened.descriptor.keyID, key: f.opened.key)
        let legacy = try SyncRecordCipher.seal(document: body, version: SyncRecordVersion(profileID: first.version.profileID, revisionID: UUID()),
            spaceID: f.opened.descriptor.spaceID, keyID: f.opened.descriptor.keyID, key: f.opened.key)
        await #expect(throws: SyncStoreError.invalidRecord) { try await f.receive(legacy, store: f.bStore, inbound: f.bInbound) }
        #expect(try await f.b.records().first?.name == "Initial")
        #expect(try await f.bStore.candidates().filter { $0.validationState != nil }.count == 1)
    }

    @Test func copiedRawRevisionWithDifferentContentFailsBeforeMetadataChanges() async throws {
        let f = try InboundFixture(); defer { f.remove() }
        let (profile, first) = try await f.seed()
        let old = try await f.b.currentSyncDocument(for: profile.id)
        let corrupt = LibrarySyncDocument(schemaVersion: 1, profileID: profile.id, name: "Collision", source: .local,
            sourceRevisionID: old.sourceRevisionID, yaml: Data("rules: []\n".utf8), subscriptionURL: nil, order: old.order, collection: old.collection)
        let record = try SyncRecordCipher.seal(document: JSONEncoder().encode(corrupt), version: SyncRecordVersion(profileID: profile.id, revisionID: UUID()),
            parentRevisionID: first.version.revisionID, spaceID: f.opened.descriptor.spaceID, keyID: f.opened.descriptor.keyID, key: f.opened.key,
            clock: first.clock!.incrementing(replicaID: UUID()))
        try await f.receive(record, store: f.bStore, inbound: f.bInbound)
        await #expect(throws: ProfileLibraryError.corruptStore) { try await f.bInbound.applyPending() }
        #expect(try await f.b.content(for: profile.id) == f.yaml)
        #expect(try await f.b.records().first?.name == "Initial")
    }
}
