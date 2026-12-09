import CloudKit
import CryptoKit
import Foundation
import Testing
@testable import VeluneConfiguration
@testable import VeluneSync

private struct ScopeValidator: ProfileValidating { func validate(_ content: Data) {} }
private struct ScopeFetcher: SubscriptionFetching {
    func fetch(_ url: URL, etag: String?) -> DownloadedSubscription { DownloadedSubscription(content: Data("rules: [MATCH,DIRECT]".utf8)) }
}
private final class ScopeSecrets: ProfileSecretStoring, @unchecked Sendable {
    private let lock = NSLock(); private var sources: [UUID: URL] = [:]
    func saveSource(_ url: URL, for id: UUID) { lock.withLock { sources[id] = url } }
    func source(for id: UUID) throws -> URL {
        try lock.withLock { guard let source = sources[id] else { throw ProfileLibraryError.credentialsUnavailable }; return source }
    }
    func removeSource(for id: UUID) { _ = lock.withLock { sources.removeValue(forKey: id) } }
}
private actor SuspendedScopeFetcher: SubscriptionFetching {
    private var continuation: CheckedContinuation<DownloadedSubscription, any Error>?
    private var entered: CheckedContinuation<Void, Never>?
    func fetch(_ url: URL, etag: String?) async throws -> DownloadedSubscription {
        try await withCheckedThrowingContinuation { continuation = $0; entered?.resume(); entered = nil }
    }
    func wait() async { if continuation != nil { return }; await withCheckedContinuation { entered = $0 } }
    func answer() { continuation?.resume(returning: DownloadedSubscription(content: Data("rules: [MATCH,DIRECT]".utf8))); continuation = nil }
}
private actor SuspendedScopeValidator: ProfileValidating {
    private var continuation: CheckedContinuation<Void, Never>?
    private var entered: CheckedContinuation<Void, Never>?
    func validate(_ content: Data) async { await withCheckedContinuation { continuation = $0; entered?.resume(); entered = nil } }
    func wait() async { if continuation != nil { return }; await withCheckedContinuation { entered = $0 } }
    func answer() { continuation?.resume(); continuation = nil }
}

struct LibrarySyncCoordinatorTests {
    private let yaml = Data("rules: [MATCH,DIRECT]".utf8)
    private func root() -> URL { FileManager.default.temporaryDirectory.appendingPathComponent("velune-library-sync-" + UUID().uuidString) }
    private func opened(_ owner: String = "owner-A") throws -> OpenedSyncSpace {
        let account = try SyncAccountIdentity(containerIdentifier: "iCloud.dev.velune.prototype", accountRecordName: owner)
        let key = SymmetricKey(size: .bits256), descriptor = try SyncSpaceDescriptor.create(account: account, key: key)
        return OpenedSyncSpace(account: account, descriptor: descriptor, key: key)
    }
    private func library(_ root: URL, fetcher: any SubscriptionFetching = ScopeFetcher(), validator: any ProfileValidating = ScopeValidator()) throws -> ProfileLibrary {
        try ProfileLibrary(root: root.appendingPathComponent("library"), secrets: ScopeSecrets(), fetcher: fetcher, validator: validator)
    }
    private func upload(_ record: EncryptedSyncRecord, store: SyncOutboxStore, root: URL) async throws {
        let asset = try CloudRecordCodec.prepare(record, directory: root.appendingPathComponent("assets"))
        try await CloudSyncEventGate(store: store).uploaded(asset.record)
    }
    private func document(_ record: EncryptedSyncRecord, opened: OpenedSyncSpace) throws -> LibrarySyncDocument {
        let data = try #require(try SyncRecordCipher.open(record, spaceID: opened.descriptor.spaceID, keyID: opened.descriptor.keyID, key: opened.key))
        return try JSONDecoder().decode(LibrarySyncDocument.self, from: data)
    }

    @Test func enrollmentPersistsWithoutChangingSelectedProfileAndNewImportsJoinCapturedScope() async throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let library = try library(root), opened = try opened()
        let first = try await library.importLocal(name: "Synced", content: yaml)
        let local = try await library.importLocal(name: "Device only", content: yaml)
        try await library.select(local.id)
        try await library.enableSyncScope(opened, enrolling: [first.id])
        #expect(try await library.selectedProfileID() == local.id)
        #expect(try await library.syncMembership(for: local.id) == nil)
        let binding = try #require(await library.activeSyncBinding())
        #expect(binding.accountStorageID == opened.account.storageID)
        let fresh = try await library.importLocal(name: "New", content: yaml)
        #expect(try await library.syncMembership(for: fresh.id)?.binding == binding)
        let reopened = try self.library(root)
        #expect(try await reopened.activeSyncBinding() == binding)
        #expect(try await reopened.selectedProfileID() == local.id)
        #expect(Set(try await reopened.syncWorkProfileIDs(opened)) == [first.id, fresh.id])
        await #expect(throws: LibrarySyncError.scopedAcknowledgementRequired) {
            let token = try #require(await reopened.pendingSyncChanges().first { $0.profileID == first.id })
            try await reopened.acknowledgeSyncChange(token)
        }
    }

    @Test func editDuringUploadWaitsForParentConfirmationAndReusesFrozenCiphertext() async throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let library = try library(root), opened = try opened()
        let profile = try await library.importLocal(name: "Before", content: yaml)
        try await library.enableSyncScope(opened, enrolling: [profile.id])
        let store = try SyncOutboxStore(root: root.appendingPathComponent("outbox"), scope: opened.descriptor.scope)
        let coordinator = try LibrarySyncCoordinator(library: library, store: store, opened: opened)
        _ = try await coordinator.runOnce()
        let first = try #require(await store.pendingRecords().first)
        try await library.rename(profile.id, to: "After")
        _ = try await coordinator.runOnce()
        #expect(try await store.pendingRecords() == [first])
        #expect(try document(first, opened: opened).name == "Before")
        let newer = try #require(await library.pendingSyncChanges().first)
        try await upload(first, store: store, root: root)
        _ = try await coordinator.runOnce()
        let second = try #require(await store.pendingRecords().first)
        #expect(second.version.revisionID == newer.changeID)
        #expect(second.parentRevisionID == first.version.revisionID)
        #expect(try document(second, opened: opened).name == "After")
        #expect(try await library.pendingSyncChanges() == [newer])
        try await upload(second, store: store, root: root)
        let complete = try await coordinator.runOnce()
        #expect(complete.outboundRecords == 0 && complete.pendingLocalProfiles == 0)
        #expect(try await library.syncMembership(for: profile.id)?.acknowledgedRevisionID == second.version.revisionID)
        #expect(try await library.preparedSyncExports(opened).isEmpty)
    }

    @Test func reservationSurvivesReopenBeforeOutboxEnqueue() async throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let library = try library(root), opened = try opened()
        let profile = try await library.importLocal(name: "Reserved", content: yaml)
        try await library.enableSyncScope(opened, enrolling: [profile.id])
        let reserved = try #require(await library.prepareSyncExport(for: profile.id, opened: opened))
        let reopened = try self.library(root)
        let store = try SyncOutboxStore(root: root.appendingPathComponent("outbox"), scope: opened.descriptor.scope)
        _ = try await LibrarySyncCoordinator(library: reopened, store: store, opened: opened).runOnce()
        #expect(try await store.pendingRecords() == [reserved.encrypted])
        #expect(try await reopened.prepareSyncExport(for: profile.id, opened: opened)?.fingerprint == reserved.fingerprint)
    }

    @Test func confirmedLeaseRecoversBothCrossDatabaseInterruptionWindows() async throws {
        for consumeReceiptBeforeRestart in [false, true] {
            let root = root(); defer { try? FileManager.default.removeItem(at: root) }
            let library = try library(root), opened = try opened()
            let profile = try await library.importLocal(name: "Initial", content: yaml)
            try await library.enableSyncScope(opened, enrolling: [profile.id])
            let store = try SyncOutboxStore(root: root.appendingPathComponent("outbox"), scope: opened.descriptor.scope)
            _ = try await LibrarySyncCoordinator(library: library, store: store, opened: opened).runOnce()
            let first = try #require(await store.pendingRecords().first)
            try await library.rename(profile.id, to: "Still dirty")
            try await upload(first, store: store, root: root)
            let receipt = try #require(await store.uploadReceipts().first)
            #expect(try await library.confirmSyncUpload(receipt, opened: opened))
            if consumeReceiptBeforeRestart { try await store.consumeUploadReceipt(receipt) }
            let reopened = try self.library(root), restoredStore = try SyncOutboxStore(root: root.appendingPathComponent("outbox"), scope: opened.descriptor.scope)
            _ = try await LibrarySyncCoordinator(library: reopened, store: restoredStore, opened: opened).runOnce()
            let next = try #require(await restoredStore.pendingRecords().first)
            #expect(next.parentRevisionID == first.version.revisionID)
            #expect(try document(next, opened: opened).name == "Still dirty")
            #expect(try await restoredStore.uploadReceipts().isEmpty)
        }
    }

    @Test func accountSwitchDoesNotReassignOldProfilesAndStaleDisableCannotClearNewScope() async throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let library = try library(root), first = try opened(), second = try opened("owner-B")
        let old = try await library.importLocal(name: "Owner A", content: yaml)
        try await library.enableSyncScope(first, enrolling: [old.id])
        let oldBinding = try #require(await library.activeSyncBinding())
        await #expect(throws: LibrarySyncError.belongsToAnotherScope) { try await library.enableSyncScope(second, enrolling: [old.id]) }
        #expect(try await library.activeSyncBinding() == oldBinding)
        try await library.disableSyncScope(expected: oldBinding)
        try await library.enableSyncScope(second, enrolling: [])
        await #expect(throws: LibrarySyncError.scopeDisabled) { try await library.disableSyncScope(expected: oldBinding) }
        let fresh = try await library.importLocal(name: "Owner B", content: yaml)
        try await library.rename(old.id, to: "Edited A while B active")
        #expect(try await library.syncWorkProfileIDs(second) == [fresh.id])
        #expect(try await library.syncMembership(for: old.id)?.binding == oldBinding)
        await #expect(throws: LibrarySyncError.scopeDisabled) { try await library.prepareSyncExport(for: old.id, opened: first) }
        #expect(try await library.content(for: old.id) == yaml)
    }

    @Test func deletionDuringUploadPreservesFrozenDocumentThenSendsChildTombstone() async throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let library = try library(root), opened = try opened()
        let profile = try await library.importLocal(name: "Delete later", content: yaml)
        try await library.enableSyncScope(opened, enrolling: [profile.id])
        let store = try SyncOutboxStore(root: root.appendingPathComponent("outbox"), scope: opened.descriptor.scope)
        let coordinator = try LibrarySyncCoordinator(library: library, store: store, opened: opened)
        _ = try await coordinator.runOnce()
        let first = try #require(await store.pendingRecords().first)
        #expect(try await library.remove(profile.id))
        _ = try await coordinator.runOnce()
        #expect(try await store.pendingRecords() == [first])
        try await upload(first, store: store, root: root)
        _ = try await coordinator.runOnce()
        let tombstone = try #require(await store.pendingRecords().first)
        #expect(tombstone.deleted && tombstone.parentRevisionID == first.version.revisionID)
        try await upload(tombstone, store: store, root: root)
        _ = try await coordinator.runOnce()
        #expect(try await library.syncMembership(for: profile.id)?.acknowledgedTombstone == true)
        #expect(try await library.syncWorkProfileIDs(opened).isEmpty)
    }

    @Test func subscriptionImportKeepsStartingScopeAcrossAccountSwitch() async throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let fetcher = SuspendedScopeFetcher(), library = try library(root, fetcher: fetcher)
        let first = try opened(), second = try opened("owner-B")
        try await library.enableSyncScope(first, enrolling: [])
        let importing = Task { try await library.addSubscription(name: "Started in A", url: URL(string: "https://fixture.invalid/sub")!) }
        await fetcher.wait()
        try await library.enableSyncScope(second, enrolling: [])
        await fetcher.answer()
        let profile = try await importing.value
        #expect(try await library.syncMembership(for: profile.id)?.binding.accountStorageID == first.account.storageID)
        #expect(try await library.syncWorkProfileIDs(second).isEmpty)
        try await library.enableSyncScope(first, enrolling: [])
        #expect(try await library.syncWorkProfileIDs(first) == [profile.id])
    }

    @Test func importStartedWithoutSyncDoesNotJoinAccountEnabledWhileValidating() async throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let validator = SuspendedScopeValidator(), library = try library(root, validator: validator), opened = try opened()
        let importing = Task { try await library.importLocal(name: "Local intent", content: yaml) }
        await validator.wait()
        try await library.enableSyncScope(opened, enrolling: [])
        await validator.answer()
        let profile = try await importing.value
        #expect(try await library.syncMembership(for: profile.id) == nil)
        #expect(try await library.syncWorkProfileIDs(opened).isEmpty)
    }

    @Test func mismatchedReceiptCannotClearDirtyMarkerAndOldReleaseCannotRemoveNextLease() async throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let library = try library(root), opened = try opened()
        let profile = try await library.importLocal(name: "Original", content: yaml)
        try await library.enableSyncScope(opened, enrolling: [profile.id])
        let prepared = try #require(await library.prepareSyncExport(for: profile.id, opened: opened))
        let wrong = SyncUploadReceipt(version: prepared.encrypted.version, fingerprint: String(repeating: "0", count: 64))
        await #expect(throws: LibrarySyncError.conflictingReceipt) { try await library.confirmSyncUpload(wrong, opened: opened) }
        #expect(try await library.pendingSyncChanges().count == 1)
        let store = try SyncOutboxStore(root: root.appendingPathComponent("outbox"), scope: opened.descriptor.scope)
        try await store.enqueue(prepared.encrypted)
        try await library.rename(profile.id, to: "Next")
        try await upload(prepared.encrypted, store: store, root: root)
        _ = try await LibrarySyncCoordinator(library: library, store: store, opened: opened).runOnce()
        let next = try #require(await library.preparedSyncExports(opened).first)
        #expect(try await library.releaseConfirmedSyncExport(prepared.encrypted.version, fingerprint: prepared.fingerprint, opened: opened) == false)
        #expect(try await library.preparedSyncExports(opened).first?.encrypted == next.encrypted)
    }

    @Test func subscriptionSourceAppearsOnlyInsideAuthenticatedFrozenBody() async throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let library = try library(root), opened = try opened()
        let source = URL(string: "https://fixture.invalid/sub?token=private-frozen-source-marker")!
        let profile = try await library.addSubscription(name: "Sensitive", url: source)
        try await library.enableSyncScope(opened, enrolling: [profile.id])
        let prepared = try #require(await library.prepareSyncExport(for: profile.id, opened: opened))
        #expect(try document(prepared.encrypted, opened: opened).subscriptionURL == source)
        for file in try FileManager.default.contentsOfDirectory(at: root.appendingPathComponent("library"), includingPropertiesForKeys: nil) where file.lastPathComponent.hasPrefix("library.sqlite") {
            #expect(!String(decoding: try Data(contentsOf: file), as: UTF8.self).contains("private-frozen-source-marker"))
        }
    }

    @Test func coordinatorRequiresEnabledMatchingScopeAndRetainsUntrackedReceipt() async throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let library = try library(root), opened = try opened()
        let store = try SyncOutboxStore(root: root.appendingPathComponent("outbox"), scope: opened.descriptor.scope)
        let coordinator = try LibrarySyncCoordinator(library: library, store: store, opened: opened)
        await #expect(throws: LibrarySyncError.scopeDisabled) { try await coordinator.runOnce() }
        try await library.enableSyncScope(opened, enrolling: [])
        let unrelated = try SyncRecordCipher.seal(document: Data("untracked".utf8), version: SyncRecordVersion(profileID: UUID(), revisionID: UUID()),
            spaceID: opened.descriptor.spaceID, keyID: opened.descriptor.keyID, key: opened.key)
        try await upload(unrelated, store: store, root: root)
        #expect(try await coordinator.runOnce().unmatchedReceipts == 1)
        #expect(try await store.uploadReceipts().count == 1)
        let other = try self.opened("owner-B"), wrongStore = try SyncOutboxStore(root: root.appendingPathComponent("other"), scope: other.descriptor.scope)
        #expect(throws: SyncStoreError.wrongSpace) { try LibrarySyncCoordinator(library: library, store: wrongStore, opened: opened) }
    }
}
