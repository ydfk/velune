#if DEBUG && targetEnvironment(simulator)
import CryptoKit
import Foundation

// 仅隔离 UITests 目录允许启用；真实 CloudKit 与可同步钥匙串都不参与。
enum SyntheticSyncSetup {
    static func make(library: ProfileLibrary, root: URL) throws -> any LibrarySyncManaging {
        let fixture = try SyntheticSyncDirectory(file: root.appendingPathComponent("synthetic-sync.json"))
        return LibrarySyncManager(library: library, bootstrap: SyncBootstrapCoordinator(directory: fixture, vault: fixture),
            root: root.appendingPathComponent("synthetic-outbox")) { store, inbound in
                SyntheticSyncTransport(store: store, inbound: inbound, root: root.appendingPathComponent("synthetic-assets"))
            }
    }
}
private actor SyntheticSyncDirectory: SyncSpaceDirectory, SyncKeyVault {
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
    private func persist() throws {
        try JSONEncoder().encode(saved).write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }
}
private actor SyntheticSyncTransport: LibrarySyncTransport {
    private let store: SyncOutboxStore
    private let gate: CloudSyncEventGate
    private let root: URL
    private var stopped = false
    init(store: SyncOutboxStore, inbound: any SyncCandidateIngesting, root: URL) {
        self.store = store; gate = CloudSyncEventGate(store: store, ingestor: inbound); self.root = root
    }
    func start() { stopped = false }
    func refreshPending() {}
    func synchronizeNow() async throws {
        guard !stopped else { throw CancellationError() }
        for record in try await store.pendingRecords() {
            try Task.checkCancellation()
            let asset = try CloudRecordCodec.prepare(record, directory: root)
            defer { try? FileManager.default.removeItem(at: asset.assetURL) }
            try await gate.uploaded(asset.record)
        }
    }
    func status() -> CloudSyncDriverStatus { CloudSyncDriverStatus(phase: stopped ? .stopped : .ready, issue: nil) }
    func stop() async { stopped = true; await gate.halt() }
}
#endif
