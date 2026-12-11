import Foundation
import Testing
@testable import VeluneConfiguration
@testable import VeluneSync

private actor BackupNoNetwork: SubscriptionFetching {
    private(set) var calls = 0
    func fetch(_ url: URL, etag: String?) throws -> DownloadedSubscription { calls += 1; throw SubscriptionDownloadError.transport }
}
private final class BackupFailingSecrets: ProfileSecretStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [UUID: URL] = [:]
    private var saves = 0
    var failRemoval = true
    func saveSource(_ url: URL, for id: UUID) throws {
        try lock.withLock {
            guard saves == 0 else { throw ProfileLibraryError.credentialsUnavailable }
            saves += 1; values[id] = url
        }
    }
    func source(for id: UUID) throws -> URL { try lock.withLock { guard let value = values[id] else { throw ProfileLibraryError.credentialsUnavailable }; return value } }
    func removeSource(for id: UUID) throws { try lock.withLock { guard !failRemoval else { throw ProfileLibraryError.credentialsUnavailable }; values.removeValue(forKey: id) } }
    var count: Int { lock.withLock { values.count } }
}

struct LibraryBackupTests {
    @Test func appendRestoresSourcesCollectionsAndOrderWithoutSelectionNetworkOrEnrollment() async throws {
        let network = BackupNoNetwork(), f = try InboundFixture(bFetcher: network); defer { f.remove() }
        let local = try await f.a.importLocal(name: "Local", content: f.yaml)
        let remote = try await f.a.addSubscription(name: "Subscription", url: URL(string: "https://fixture.invalid/sub?token=synthetic")!)
        _ = try await f.a.updateNodeCollection(for: local.id, edit: .favorite(NodeFavorite(group: "Choice", node: "B", kind: "Direct"), enabled: true))
        _ = try await f.a.updateNodeCollection(for: local.id, edit: .pin(PinnedNodeGroup(name: "Choice", kind: "Selector"), enabled: true))
        _ = try await f.a.updateNodeCollection(for: local.id, edit: .sort(group: "Choice", order: .name))
        try await f.a.reorder([remote.id, local.id])
        let archive = try await f.a.backupArchive(selecting: [local.id, remote.id])
        let existing = try await f.b.importLocal(name: "Existing", content: f.yaml)
        try await f.b.select(existing.id); try await f.b.enableSyncScope(f.opened, enrolling: [existing.id])
        let before = try await f.b.records().first!
        let result = try await f.b.restoreBackup(BackupRestoreRequest(archive: archive, selectedIDs: [local.id, remote.id]))
        #expect(!result.joinedSync && result.profileIDs.count == 2)
        #expect(Set(result.profileIDs).isDisjoint(with: [local.id, remote.id, existing.id]))
        #expect(try await f.b.selectedProfileID() == existing.id)
        #expect(try await f.b.records().first == before)
        let restored = try await f.b.records().filter { result.profileIDs.contains($0.id) }
        #expect(restored.map(\.name) == ["Subscription", "Local"])
        let subscription = try #require(restored.first)
        #expect(try await f.b.currentSyncDocument(for: subscription.id).subscriptionURL?.absoluteString == "https://fixture.invalid/sub?token=synthetic")
        let favorite = try await f.b.nodeCollection(for: restored[1].id)
        #expect(favorite.favorites.count == 1 && favorite.pins.count == 1 && favorite.sortOrders["Choice"] == .name)
        #expect(favorite.profileID == restored[1].id)
        for id in result.profileIDs { #expect(try await f.b.syncMembership(for: id) == nil) }
        #expect(await network.calls == 0)
    }
    @Test func explicitSyncChoiceAttachesOnlyToExpectedActiveSpace() async throws {
        let f = try InboundFixture(); defer { f.remove() }
        let profile = try await f.a.importLocal(name: "Local", content: f.yaml)
        let archive = try await f.a.backupArchive(selecting: [profile.id])
        try await f.b.enableSyncScope(f.opened, enrolling: [])
        let binding = try #require(await f.b.activeSyncBinding())
        let result = try await f.b.restoreBackup(BackupRestoreRequest(archive: archive, selectedIDs: [profile.id], joinCurrentSync: true, expectedBinding: binding))
        #expect(result.joinedSync)
        #expect(try await f.b.syncMembership(for: result.profileIDs[0])?.binding == binding)
    }
    @Test func missingSelectedContentOrCredentialsAreNeverSilentlyOmitted() async throws {
        let f = try InboundFixture(); defer { f.remove() }
        let local = try await f.b.importLocal(name: "Local", content: f.yaml)
        let sub = try await f.b.addSubscription(name: "Sub", url: URL(string: "https://fixture.invalid/sub")!)
        try f.bSecrets.removeSource(for: sub.id)
        await #expect(throws: ProfileLibraryError.credentialsUnavailable) { try await f.b.backupArchive(selecting: [local.id, sub.id]) }
        let url = f.root.appendingPathComponent("b/profile-content").appendingPathComponent(local.id.uuidString).appendingPathComponent(local.revisionID.uuidString + ".yaml")
        try Data("tampered".utf8).write(to: url)
        await #expect(throws: ProfileLibraryError.corruptStore) { try await f.b.backupArchive(selecting: [local.id]) }
    }
    @Test func credentialFailureRollsBackWholeBatchAndDurableCleanupSurvivesReopen() async throws {
        let f = try InboundFixture(); defer { f.remove() }
        let a = try await f.a.addSubscription(name: "A", url: URL(string: "https://fixture.invalid/a")!)
        let b = try await f.a.addSubscription(name: "B", url: URL(string: "https://fixture.invalid/b")!)
        let archive = try await f.a.backupArchive(selecting: [a.id, b.id])
        let secrets = BackupFailingSecrets(), root = f.root.appendingPathComponent("target")
        let library = try ProfileLibrary(root: root, secrets: secrets, fetcher: InboundFetcher(), validator: InboundValidator())
        let original = try await library.importLocal(name: "Original", content: f.yaml)
        try await library.select(original.id)
        await #expect(throws: ProfileLibraryError.credentialsUnavailable) { try await library.restoreBackup(BackupRestoreRequest(archive: archive, selectedIDs: [a.id, b.id])) }
        #expect(try await library.records() == [original])
        #expect(try await library.selectedProfileID() == original.id)
        #expect(secrets.count == 1)
        let reopened = try ProfileLibrary(root: root, secrets: secrets, fetcher: InboundFetcher(), validator: InboundValidator())
        secrets.failRemoval = false
        #expect(try await reopened.retryRemovalCleanup())
        #expect(secrets.count == 0)
        #expect(try await reopened.records() == [original])
        #expect(try FileManager.default.contentsOfDirectory(at: root.appendingPathComponent("profile-content"), includingPropertiesForKeys: nil).count == 1)
    }
    @Test func malformedArchiveOrSelectionCannotPartiallyRestore() async throws {
        let f = try InboundFixture(); defer { f.remove() }
        let profile = try await f.a.importLocal(name: "Local", content: f.yaml)
        let valid = try await f.a.backupArchive(selecting: [profile.id])
        #expect(throws: BackupError.invalidArchive) { try BackupArchive(profiles: valid.profiles + valid.profiles).encoded() }
        await #expect(throws: BackupError.invalidSelection) { try await f.b.restoreBackup(BackupRestoreRequest(archive: valid, selectedIDs: [UUID()])) }
        #expect(try await f.b.records().isEmpty)
        let old = valid.profiles[0]
        let invalid = LibrarySyncDocument(schemaVersion: 1, profileID: old.profileID, name: old.name, source: .local,
            sourceRevisionID: old.sourceRevisionID, yaml: Data("invalid".utf8), subscriptionURL: nil, order: 0, collection: old.collection)
        let archive = BackupArchive(profiles: [invalid])
        await #expect(throws: ProfileLibraryError.invalidContent) { try await f.b.restoreBackup(BackupRestoreRequest(archive: archive, selectedIDs: [profile.id])) }
        #expect(try await f.b.records().isEmpty)
    }
}
