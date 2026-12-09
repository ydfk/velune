import CloudKit
import CryptoKit
import Foundation
@testable import VeluneConfiguration
@testable import VeluneSync

actor ManagerDirectory: SyncSpaceDirectory, SyncKeyVault {
    var account: SyncAccountIdentity
    var descriptor: SyncSpaceDescriptor?
    var keys: [UUID: SymmetricKey] = [:]
    var reads = 0
    var creates = 0
    init(opened: OpenedSyncSpace?, account: SyncAccountIdentity) {
        self.account = account; descriptor = opened?.descriptor
        if let opened { keys[opened.descriptor.keyID] = opened.key }
    }
    func currentAccount() -> SyncAccountIdentity { reads += 1; return account }
    func descriptor(for account: SyncAccountIdentity) throws -> SyncSpaceDescriptor? {
        guard account == self.account else { throw SyncBootstrapError.accountChanged }; return descriptor
    }
    func createIfAbsent(_ candidate: SyncSpaceDescriptor, account: SyncAccountIdentity) throws -> SyncSpaceDescriptor {
        guard keys[candidate.keyID] != nil else { throw SyncManagementIssue.keyUnavailable }
        if let descriptor { return descriptor }
        creates += 1; descriptor = candidate; return candidate
    }
    func key(for reference: SyncKeyReference) -> SymmetricKey? { keys[reference.keyID] }
    func addKey(_ key: SymmetricKey, for reference: SyncKeyReference) { keys[reference.keyID] = key }
    func clearDescriptor() { descriptor = nil }
    func removeKeys() { keys.removeAll() }
    func switchAccount(_ opened: OpenedSyncSpace) { account = opened.account; descriptor = opened.descriptor; keys = [opened.descriptor.keyID: opened.key] }
}
actor ManagerTransportControl {
    var store: SyncOutboxStore?
    var startedWith: [[SyncRecordVersion]] = []
    var starts = 0
    var syncs = 0
    var stops = 0
    var suspendStart = false
    var statusIssue: CloudSyncIssue?
    private var continuation: CheckedContinuation<Void, any Error>?
    private var waiter: CheckedContinuation<Void, Never>?
    func recordStart(_ versions: [SyncRecordVersion]) { startedWith.append(versions) }
    func attach(_ store: SyncOutboxStore) { self.store = store }
    func armStart() { suspendStart = true }
    func start() async throws {
        starts += 1
        if suspendStart {
            try await withCheckedThrowingContinuation { continuation = $0; waiter?.resume(); waiter = nil }
        }
    }
    func waitForStart() async { if continuation != nil { return }; await withCheckedContinuation { waiter = $0 } }
    func stop() { stops += 1; continuation?.resume(throwing: CancellationError()); continuation = nil; suspendStart = false }
    func synchronize() { syncs += 1 }
    func setIssue(_ issue: CloudSyncIssue?) { statusIssue = issue }
}
actor ManagerTransport: LibrarySyncTransport {
    let control: ManagerTransportControl
    let store: SyncOutboxStore
    var gate: CloudSyncEventGate
    let inbound: any SyncCandidateIngesting
    var stopped = false
    let root: URL
    init(control: ManagerTransportControl, store: SyncOutboxStore, inbound: any SyncCandidateIngesting, root: URL) {
        self.control = control; self.store = store; self.inbound = inbound; gate = CloudSyncEventGate(store: store, ingestor: inbound); self.root = root
    }
    func start() async throws {
        stopped = false; gate = CloudSyncEventGate(store: store, ingestor: inbound)
        await control.attach(store)
        try await control.recordStart(store.pendingRecords().map(\.version))
        try await control.start()
    }
    func refreshPending() {}
    func synchronizeNow() async throws {
        await control.synchronize()
        if await control.statusIssue != nil { return }
        for record in try await store.pendingRecords() {
            let asset = try CloudRecordCodec.prepare(record, directory: root)
            defer { try? FileManager.default.removeItem(at: asset.assetURL) }
            try await gate.uploaded(asset.record)
        }
    }
    func status() async -> CloudSyncDriverStatus { await CloudSyncDriverStatus(phase: .ready, issue: control.statusIssue) }
    func stop() async { guard !stopped else { return }; stopped = true; await control.stop(); await gate.halt() }
}
struct ManagerFixture {
    let f: InboundFixture
    let directory: ManagerDirectory
    let control = ManagerTransportControl()
    let manager: LibrarySyncManager
    init(existing: Bool = true) throws {
        f = try InboundFixture()
        directory = ManagerDirectory(opened: existing ? f.opened : nil, account: f.opened.account)
        let control = control, root = f.root
        manager = LibrarySyncManager(library: f.a, bootstrap: SyncBootstrapCoordinator(directory: directory, vault: directory),
            root: root.appendingPathComponent("manager-outbox")) { store, inbound in
                ManagerTransport(control: control, store: store, inbound: inbound, root: root.appendingPathComponent("manager-assets"))
            }
    }
}
