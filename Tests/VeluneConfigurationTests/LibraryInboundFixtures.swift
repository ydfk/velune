import CloudKit
import CryptoKit
import Foundation
@testable import VeluneConfiguration
@testable import VeluneSync

struct InboundValidator: ProfileValidating, BackupProfileValidating {
    func validateForBackupRestore(_ content: Data) throws -> BackupValidationResult { try validate(content); return .ready }
    func validate(_ content: Data) throws {
        if content == Data("invalid".utf8) { throw ProfileLibraryError.invalidContent }
    }
}
struct InboundFetcher: SubscriptionFetching {
    func fetch(_ url: URL, etag: String?) -> DownloadedSubscription { DownloadedSubscription(content: Data("rules:\n - MATCH,DIRECT\n".utf8)) }
}
final class InboundSecrets: ProfileSecretStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [UUID: URL] = [:]
    private var fail = false
    private var failRemoval = false
    func setRemovalFailure(_ value: Bool) { lock.withLock { failRemoval = value } }
    func setFailure(_ value: Bool) { lock.withLock { fail = value } }
    func saveSource(_ url: URL, for id: UUID) throws {
        try lock.withLock { if fail { throw ProfileLibraryError.credentialsUnavailable }; values[id] = url }
    }
    func source(for id: UUID) throws -> URL {
        try lock.withLock { guard let source = values[id] else { throw ProfileLibraryError.credentialsUnavailable }; return source }
    }
    func removeSource(for id: UUID) throws {
        try lock.withLock { if failRemoval { throw ProfileLibraryError.credentialsUnavailable }; values.removeValue(forKey: id) }
    }
    var count: Int { lock.withLock { values.count } }
}
struct InboundFixture {
    let root: URL
    let opened: OpenedSyncSpace
    let a: ProfileLibrary
    let b: ProfileLibrary
    let aStore: SyncOutboxStore
    let bStore: SyncOutboxStore
    let aInbound: LibraryInboundCoordinator
    let bInbound: LibraryInboundCoordinator
    let bSecrets: InboundSecrets
    let yaml = Data("rules:\n - MATCH,DIRECT\n".utf8)
    init(bValidator: any ProfileValidating = InboundValidator(), bFetcher: any SubscriptionFetching = InboundFetcher()) throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("velune-inbound-" + UUID().uuidString)
        let account = try SyncAccountIdentity(containerIdentifier: "iCloud.dev.velune.prototype", accountRecordName: "synthetic-owner")
        let key = SymmetricKey(size: .bits256)
        opened = OpenedSyncSpace(account: account, descriptor: try SyncSpaceDescriptor.create(account: account, key: key), key: key)
        a = try ProfileLibrary(root: root.appendingPathComponent("a"), secrets: InboundSecrets(), fetcher: InboundFetcher(), validator: InboundValidator())
        bSecrets = InboundSecrets()
        b = try ProfileLibrary(root: root.appendingPathComponent("b"), secrets: bSecrets, fetcher: bFetcher, validator: bValidator)
        aStore = try SyncOutboxStore(root: root.appendingPathComponent("as"), scope: opened.descriptor.scope)
        bStore = try SyncOutboxStore(root: root.appendingPathComponent("bs"), scope: opened.descriptor.scope)
        aInbound = try LibraryInboundCoordinator(library: a, store: aStore, opened: opened)
        bInbound = try LibraryInboundCoordinator(library: b, store: bStore, opened: opened)
    }
    func remove() { try? FileManager.default.removeItem(at: root) }
    func seed(subscription: Bool = false) async throws -> (ProfileRecord, EncryptedSyncRecord) {
        let profile: ProfileRecord
        if subscription { profile = try await a.addSubscription(name: "Initial", url: URL(string: "https://fixture.invalid/old?token=secret")!) }
        else { profile = try await a.importLocal(name: "Initial", content: yaml) }
        try await a.enableSyncScope(opened, enrolling: [profile.id])
        try await b.enableSyncScope(opened, enrolling: [])
        let record = try await flush(a, aStore, aInbound)
        try await receive(record, store: bStore, inbound: bInbound)
        _ = try await aInbound.applyPending(); _ = try await bInbound.applyPending()
        return (profile, record)
    }
    func flush(_ library: ProfileLibrary, _ store: SyncOutboxStore, _ inbound: LibraryInboundCoordinator) async throws -> EncryptedSyncRecord {
        let outbound = try LibrarySyncCoordinator(library: library, store: store, opened: opened)
        _ = try await outbound.runOnce()
        guard let record = try await store.pendingRecords().first else { throw LibrarySyncError.invalidExport }
        let asset = try CloudRecordCodec.prepare(record, directory: root.appendingPathComponent("assets"))
        defer { try? FileManager.default.removeItem(at: asset.assetURL) }
        try await CloudSyncEventGate(store: store, ingestor: inbound).uploaded(asset.record)
        _ = try await outbound.runOnce()
        return record
    }
    func receive(_ record: EncryptedSyncRecord, store: SyncOutboxStore, inbound: LibraryInboundCoordinator) async throws {
        let asset = try CloudRecordCodec.prepare(record, directory: root.appendingPathComponent("assets"))
        defer { try? FileManager.default.removeItem(at: asset.assetURL) }
        try await CloudSyncEventGate(store: store, ingestor: inbound).receive(asset.record)
    }
    func head(from previous: EncryptedSyncRecord, name: String = "Remote", url: URL? = nil, yaml: Data? = nil,
              clock: SyncCausalClock? = nil, deleting: Bool = false) throws -> EncryptedSyncRecord {
        let data = try SyncRecordCipher.open(previous, spaceID: opened.descriptor.spaceID, keyID: opened.descriptor.keyID, key: opened.key)!
        let old = try JSONDecoder().decode(LibrarySyncDocument.self, from: data)
        let document = LibrarySyncDocument(schemaVersion: 1, profileID: old.profileID, name: name, source: url == nil ? old.source : .subscription,
            sourceRevisionID: yaml == nil ? old.sourceRevisionID : UUID(), yaml: yaml ?? old.yaml,
            subscriptionURL: url ?? old.subscriptionURL, order: old.order, collection: old.collection)
        return try SyncRecordCipher.seal(document: deleting ? nil : JSONEncoder().encode(document),
            version: SyncRecordVersion(profileID: old.profileID, revisionID: UUID()), parentRevisionID: previous.version.revisionID,
            spaceID: opened.descriptor.spaceID, keyID: opened.descriptor.keyID, key: opened.key,
            clock: clock ?? previous.clock!.incrementing(replicaID: UUID()))
    }
}
