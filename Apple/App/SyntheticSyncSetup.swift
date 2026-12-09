#if DEBUG && targetEnvironment(simulator)
import CryptoKit
import Foundation

// 仅隔离 UITests 目录允许启用；真实 CloudKit 与可同步钥匙串都不参与。
enum SyntheticSyncSetup {
    static func make(library: ProfileLibrary, root: URL) throws -> any LibrarySyncManaging {
        let fixture = try SyntheticSyncDirectory(file: root.appendingPathComponent("synthetic-sync.json"))
        return LibrarySyncManager(library: library, bootstrap: SyncBootstrapCoordinator(directory: fixture, vault: fixture),
            root: root.appendingPathComponent("synthetic-outbox")) { store, inbound in
                SyntheticSyncTransport(store: store, inbound: inbound, directory: fixture, root: root.appendingPathComponent("synthetic-assets"))
            }
    }
}
actor SyntheticSyncDirectory: SyncSpaceDirectory, SyncKeyVault {
    private struct Saved: Codable { var descriptor: SyncSpaceDescriptor?; var keys: [UUID: Data] = [:] }
    private let file: URL
    private let account: SyncAccountIdentity
    private var saved: Saved
    init(file: URL) throws {
        self.file = file
        account = try SyncAccountIdentity(containerIdentifier: "iCloud.dev.velune.prototype", accountRecordName: "synthetic-settings-owner")
        saved = FileManager.default.fileExists(atPath: file.path) ? try JSONDecoder().decode(Saved.self, from: Data(contentsOf: file)) : Saved()
    }
    func currentAccount() -> SyncAccountIdentity { account }
    func descriptor(for account: SyncAccountIdentity) throws -> SyncSpaceDescriptor? {
        guard account == self.account else { throw SyncBootstrapError.accountChanged }; return saved.descriptor
    }
    func createIfAbsent(_ candidate: SyncSpaceDescriptor, account: SyncAccountIdentity) throws -> SyncSpaceDescriptor {
        if let previous = try descriptor(for: account) { return previous }
        saved.descriptor = candidate; try persist(); return candidate
    }
    func key(for reference: SyncKeyReference) -> SymmetricKey? { saved.keys[reference.keyID].map(SymmetricKey.init(data:)) }
    func addKey(_ key: SymmetricKey, for reference: SyncKeyReference) throws {
        saved.keys[reference.keyID] = key.withUnsafeBytes { Data($0) }; try persist()
    }
    func openedSpace() throws -> OpenedSyncSpace {
        guard let descriptor = saved.descriptor, let bytes = saved.keys[descriptor.keyID] else { throw SyncManagementIssue.keyUnavailable }
        return OpenedSyncSpace(account: account, descriptor: descriptor, key: SymmetricKey(data: bytes))
    }
    private func persist() throws {
        try JSONEncoder().encode(saved).write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }
}
private actor SyntheticSyncTransport: LibrarySyncTransport {
    private let store: SyncOutboxStore
    private var gate: CloudSyncEventGate
    private let inbound: any SyncCandidateIngesting
    private let directory: SyntheticSyncDirectory
    private let root: URL
    private var stopped = false
    init(store: SyncOutboxStore, inbound: any SyncCandidateIngesting, directory: SyntheticSyncDirectory, root: URL) {
        self.store = store; self.inbound = inbound; self.directory = directory; gate = CloudSyncEventGate(store: store, ingestor: inbound); self.root = root
    }
    func start() { stopped = false; gate = CloudSyncEventGate(store: store, ingestor: inbound) }
    func refreshPending() {}
    func synchronizeNow() async throws {
        guard !stopped else { throw CancellationError() }
        for record in try await store.pendingRecords() {
            try Task.checkCancellation()
            if ProcessInfo.processInfo.environment["VELUNE_UI_TEST_UPLOAD_COLLISION"] == "1",
               !FileManager.default.fileExists(atPath: root.appendingPathComponent("collision-created").path) {
                try await injectCollision(record)
                return
            }
            let asset = try CloudRecordCodec.prepare(record, directory: root)
            defer { try? FileManager.default.removeItem(at: asset.assetURL) }
            try await gate.uploaded(asset.record)
        }
    }
    func status() async -> CloudSyncDriverStatus {
        do { return CloudSyncDriverStatus(phase: stopped ? .stopped : .ready, issue: try await store.blockedVersions().isEmpty ? nil : .conflict) }
        catch { return CloudSyncDriverStatus(phase: .failed, issue: .storage) }
    }
    private func injectCollision(_ record: EncryptedSyncRecord) async throws {
        let opened = try await directory.openedSpace()
        guard let body = try SyncRecordCipher.open(record, spaceID: opened.descriptor.spaceID, keyID: opened.descriptor.keyID, key: opened.key),
              let clock = record.clock else { throw LibrarySyncError.invalidRemote }
        let old = try JSONDecoder().decode(LibrarySyncDocument.self, from: body)
        let document = LibrarySyncDocument(schemaVersion: 1, profileID: old.profileID, name: "Cloud upload fixture", source: .local,
            sourceRevisionID: UUID(), yaml: old.yaml + Data("\n# synthetic upload collision\n".utf8), subscriptionURL: nil,
            order: old.order, collection: old.collection)
        let remote = try SyncRecordCipher.seal(document: JSONEncoder().encode(document), version: record.version,
            parentRevisionID: record.parentRevisionID, spaceID: record.spaceID, keyID: record.keyID, key: opened.key,
            clock: clock.incrementing(replicaID: UUID()))
        let asset = try CloudRecordCodec.prepare(remote, directory: root)
        defer { try? FileManager.default.removeItem(at: asset.assetURL) }
        guard try await gate.resolveSaveConflict(asset.record, sent: record) == .blocked else { throw LibrarySyncError.invalidRemote }
        try Data("synthetic only".utf8).write(to: root.appendingPathComponent("collision-created"), options: .atomic)
    }
    func stop() async { stopped = true; await gate.halt() }
}
#endif
