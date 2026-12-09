import CryptoKit
import Foundation
import SwiftData
import Testing
@testable import VeluneConfiguration
import VeluneSync

private struct JournalValidator: ProfileValidating {
    func validate(_ content: Data) throws {
        if content.starts(with: Data("invalid".utf8)) { throw ProfileLibraryError.invalidContent }
    }
}
private struct JournalFetcher: SubscriptionFetching {
    var content: Data? = Data("rules: [MATCH,DIRECT]".utf8)
    func fetch(_ url: URL, etag: String?) -> DownloadedSubscription { DownloadedSubscription(content: content, etag: "journal") }
}
private final class JournalSecrets: ProfileSecretStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [UUID: URL] = [:]
    private var unavailable = false
    func setUnavailable(_ value: Bool) { lock.withLock { unavailable = value } }
    func saveSource(_ url: URL, for id: UUID) { lock.withLock { values[id] = url } }
    func source(for id: UUID) throws -> URL {
        try lock.withLock {
            guard !unavailable, let value = values[id] else { throw ProfileLibraryError.credentialsUnavailable }
            return value
        }
    }
    func removeSource(for id: UUID) throws {
        try lock.withLock {
            guard !unavailable else { throw ProfileLibraryError.credentialsUnavailable }
            values[id] = nil
        }
    }
}

struct LibrarySyncJournalTests {
    private let yaml = Data("rules: [MATCH,DIRECT]".utf8)
    private func root() -> URL { FileManager.default.temporaryDirectory.appendingPathComponent("velune-journal-" + UUID().uuidString) }
    private func library(_ root: URL, secrets: JournalSecrets = JournalSecrets(), fetcher: JournalFetcher = JournalFetcher()) throws -> ProfileLibrary {
        try ProfileLibrary(root: root, secrets: secrets, fetcher: fetcher, validator: JournalValidator())
    }

    @Test func localMutationsPersistAndLateAcknowledgementCannotClearNewEdit() async throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let store = try library(root), first = try await store.importLocal(name: "Journal", content: yaml)
        let initial = try #require(await store.pendingSyncChanges().first)
        try await store.select(first.id)
        try await store.rename(first.id, to: "Journal")
        #expect(try await store.pendingSyncChanges() == [initial])
        await #expect(throws: ProfileLibraryError.invalidContent) { try await store.editLocal(first.id, content: Data("invalid".utf8)) }
        #expect(try await store.pendingSyncChanges() == [initial])
        try await store.rename(first.id, to: "Changed")
        let renamed = try #require(await store.pendingSyncChanges().first)
        #expect(renamed.changeID != initial.changeID)
        #expect(try await store.acknowledgeSyncChange(initial) == false)
        await #expect(throws: ProfileLibraryError.revisionConflict) { try await store.exportSyncChange(initial) }
        let edit = try await store.editLocal(first.id, content: Data("mode: direct".utf8))
        let final = try #require(await store.pendingSyncChanges().first)
        let reopened = try library(root)
        #expect(try await reopened.pendingSyncChanges() == [final])
        let exported = try await reopened.exportSyncChange(final)
        #expect(exported.document?.name == "Changed")
        #expect(exported.document?.yaml == Data("mode: direct".utf8))
        #expect(exported.document?.sourceRevisionID == edit.revisionID)
        #expect(try await reopened.selectedProfileID() == first.id)
        #expect(try await reopened.acknowledgeSyncChange(final))
        #expect(try await reopened.pendingSyncChanges().isEmpty)
    }

    @Test func renameReorderAndCollectionsAreTrackedWithoutChangingSourceRevision() async throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let store = try library(root), first = try await store.importLocal(name: "One", content: yaml)
        let second = try await store.duplicateAsLocal(first.id, name: "Two")
        for token in try await store.pendingSyncChanges() { #expect(try await store.acknowledgeSyncChange(token)) }
        try await store.reorder([second.id, first.id])
        #expect(try await store.pendingSyncChanges().count == 2)
        let old = try #require(await store.pendingSyncChanges().first { $0.profileID == first.id })
        _ = try await store.updateNodeCollection(for: first.id, edit: .favorite(NodeFavorite(group: "Choice", node: "B", kind: "Direct"), enabled: true))
        let token = try #require(await store.pendingSyncChanges().first { $0.profileID == first.id })
        #expect(token != old)
        let exported = try #require(await store.exportSyncChange(token).document)
        #expect(exported.sourceRevisionID == first.revisionID)
        #expect(exported.order == 1)
        #expect(exported.collection.favorites.map(\.node) == ["B"])
        _ = try await store.updateNodeCollection(for: first.id, edit: .favorite(NodeFavorite(group: "Choice", node: "B", kind: "Direct"), enabled: true))
        #expect(try await store.pendingSyncChanges().first { $0.profileID == first.id } == token)
    }

    @Test func completeSensitiveDocumentIsEncryptedAndMissingCredentialsDoNotDropWork() async throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let secrets = JournalSecrets(), store = try library(root, secrets: secrets)
        let source = URL(string: "https://fixture.invalid/subscription?token=sensitive-source-marker")!
        let record = try await store.addSubscription(name: "private-name-marker", url: source)
        let token = try #require(await store.pendingSyncChanges().first)
        let exported = try #require(await store.exportSyncChange(token).document)
        #expect(exported.subscriptionURL == source)
        let key = SymmetricKey(size: .bits256), keyID = UUID(), spaceID = UUID()
        let encoded = try JSONEncoder().encode(exported)
        let sealed = try SyncRecordCipher.seal(document: encoded, version: SyncRecordVersion(profileID: record.id, revisionID: token.changeID), spaceID: spaceID, keyID: keyID, key: key)
        let envelope = try JSONEncoder().encode(sealed)
        #expect(!String(decoding: envelope, as: UTF8.self).contains("private-name-marker"))
        #expect(!String(decoding: envelope, as: UTF8.self).contains("sensitive-source-marker"))
        let opened = try #require(try SyncRecordCipher.open(sealed, spaceID: spaceID, keyID: keyID, key: key))
        #expect(try JSONDecoder().decode(LibrarySyncDocument.self, from: opened) == exported)
        secrets.setUnavailable(true)
        await #expect(throws: ProfileLibraryError.credentialsUnavailable) { try await store.exportSyncChange(token) }
        #expect(try await store.pendingSyncChanges() == [token])
        #expect(try await store.content(for: record.id) == yaml)
        for file in try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) where file.lastPathComponent.hasPrefix("library.sqlite") {
            #expect(!String(decoding: try Data(contentsOf: file), as: UTF8.self).contains("sensitive-source-marker"))
        }
    }

    @Test func deletionTombstoneSurvivesCleanupFailureAndRestart() async throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let secrets = JournalSecrets(), store = try library(root, secrets: secrets)
        let record = try await store.addSubscription(name: "Delete", url: URL(string: "https://fixture.invalid/sub")!)
        let upload = try #require(await store.pendingSyncChanges().first)
        secrets.setUnavailable(true)
        #expect(try await store.remove(record.id) == false)
        #expect(try await store.acknowledgeSyncChange(upload) == false)
        let reopened = try library(root, secrets: secrets)
        let tombstone = try #require(await reopened.pendingSyncChanges().first)
        #expect(tombstone.deleted)
        #expect(try await reopened.exportSyncChange(tombstone).document == nil)
        #expect(try await reopened.records().isEmpty)
        secrets.setUnavailable(false)
        #expect(try await reopened.retryRemovalCleanup())
        #expect(try await reopened.pendingSyncChanges() == [tombstone])
        #expect(try await reopened.acknowledgeSyncChange(tombstone))
    }

    @Test func subscriptionBodyRefreshIsTrackedButNotModifiedResponseIsDeviceMetadataOnly() async throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let secrets = JournalSecrets(), store = try library(root, secrets: secrets)
        let profile = try await store.addSubscription(name: "Refresh", url: URL(string: "https://fixture.invalid/sub")!)
        let imported = try #require(await store.pendingSyncChanges().first)
        #expect(try await store.acknowledgeSyncChange(imported))
        let refreshed = try await store.updateSubscription(profile.id)
        #expect(refreshed.revisionID != profile.revisionID)
        let changed = try #require(await store.pendingSyncChanges().first)
        #expect(try await store.exportSyncChange(changed).document?.sourceRevisionID == refreshed.revisionID)
        #expect(try await store.acknowledgeSyncChange(changed))
        let conditional = try library(root, secrets: secrets, fetcher: JournalFetcher(content: nil))
        let unchanged = try await conditional.updateSubscription(profile.id)
        #expect(unchanged.revisionID == refreshed.revisionID)
        #expect(try await conditional.pendingSyncChanges().isEmpty)
    }

    @Test func upgradeBackfillIsExplicitIdempotentAndPreservesLocalSelection() async throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let id = UUID(), revision = UUID()
        do {
            let schema = Schema([StoredProfile.self, LibraryDeviceState.self, PendingProfileRemoval.self, StoredNodeCollection.self])
            let container = try ModelContainer(for: schema, configurations: [ModelConfiguration(schema: schema, url: root.appendingPathComponent("library.sqlite"), cloudKitDatabase: .none)])
            let context = ModelContext(container); context.autosaveEnabled = false
            let digest = try ProfileFiles(root: root).write(yaml, profile: id, revision: revision)
            context.insert(try StoredProfile(record: ProfileRecord(id: id, name: "Old", source: .local, revisionID: revision, updatedAt: Date(), order: 0, usage: nil), digest: digest, etag: nil))
            let selected = LibraryDeviceState(); selected.selectedProfileID = id; context.insert(selected)
            try context.save()
        }
        let store = try library(root)
        #expect(try await store.pendingSyncChanges().isEmpty)
        try await store.stageExistingProfilesForSync()
        let tokens = try await store.pendingSyncChanges()
        try await store.stageExistingProfilesForSync()
        #expect(try await store.pendingSyncChanges() == tokens)
        #expect(tokens.count == 1 && tokens[0].profileID == id)
        #expect(try await store.selectedProfileID() == id)
        #expect(try await store.content(for: id) == yaml)
    }
}
