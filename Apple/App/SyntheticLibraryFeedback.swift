#if DEBUG && targetEnvironment(simulator)
import CryptoKit
import Foundation
import SwiftUI

enum SyntheticFeedbackAction { case favorites, yaml, deletion, conflict }

// 使用真实库、认证密文、SDK 候选及不可变快照；不启动运行内核或系统 VPN。
actor SyntheticLibraryFeedback {
    static var enabled: Bool {
        ProcessInfo.processInfo.environment["VELUNE_UI_TEST_LIBRARY_FEEDBACK"] == "1" &&
            UUID(uuidString: ProcessInfo.processInfo.environment["VELUNE_UI_TEST_ROOT"] ?? "") != nil
    }
    let reference: SnapshotConfiguration
    private let library: ProfileLibrary
    private let opened: OpenedSyncSpace
    private let store: SyncOutboxStore
    private let inbound: LibraryInboundCoordinator
    private let outbound: LibrarySyncCoordinator
    private let root: URL
    private let profileID: UUID
    init(library: ProfileLibrary, opened: OpenedSyncSpace, root: URL, reference: SnapshotConfiguration) throws {
        self.library = library; self.opened = opened; self.root = root; self.reference = reference; profileID = reference.profileID
        store = try SyncOutboxStore(root: root.appendingPathComponent("feedback-outbox"), scope: opened.descriptor.scope)
        inbound = try LibraryInboundCoordinator(library: library, store: store, opened: opened)
        outbound = try LibrarySyncCoordinator(library: library, store: store, opened: opened)
    }
    static func make(library: ProfileLibrary, root: URL, profileID: UUID) async throws -> SyntheticLibraryFeedback {
        let directory = try SyntheticSyncDirectory(file: root.appendingPathComponent("synthetic-sync.json"))
        let bootstrap = SyncBootstrapCoordinator(directory: directory, vault: directory)
        var result = try await bootstrap.inspect()
        if case .unconfigured = result { result = try await bootstrap.create() }
        guard case .ready(let opened) = result else { throw SyncManagementIssue.keyUnavailable }
        try await library.enableSyncScope(opened, enrolling: [profileID])
        let snapshotRoot = root.appendingPathComponent("feedback-running")
        let reference: SnapshotConfiguration
        if FileManager.default.fileExists(atPath: snapshotRoot.appendingPathComponent("active-snapshot.json").path) {
            reference = try SnapshotReader.activeConfiguration(in: snapshotRoot)
        } else {
            let record = try await library.records().first { $0.id == profileID }
            let snapshot = RuntimeSnapshot(profileID: profileID, yaml: try await library.content(for: profileID), sourceRevisionID: record?.revisionID)
            let snapshots = SnapshotStore(container: snapshotRoot)
            try await snapshots.saveCandidate(snapshot); try await snapshots.activate(snapshot.revisionID)
            reference = try SnapshotReader.activeConfiguration(in: snapshotRoot)
        }
        return try SyntheticLibraryFeedback(library: library, opened: opened, root: root, reference: reference)
    }
    func receive(_ action: SyntheticFeedbackAction) async throws {
        _ = try await outbound.runOnce()
        let gate = CloudSyncEventGate(store: store, ingestor: inbound)
        for record in try await store.pendingRecords() { try await transfer(record, gate: gate, uploaded: true) }
        _ = try await outbound.runOnce(); _ = try await inbound.applyPending()
        let acknowledged = try await library.syncMembership(for: profileID)?.acknowledgedRevisionID
        guard let base = try await store.candidates().map({ $0.received.encrypted }).first(where: { $0.version.profileID == profileID && $0.version.revisionID == acknowledged }),
              let clock = base.clock, let bytes = try SyncRecordCipher.open(base, spaceID: opened.descriptor.spaceID, keyID: opened.descriptor.keyID, key: opened.key) else { throw LibrarySyncError.invalidRemote }
        let original = try JSONDecoder().decode(LibrarySyncDocument.self, from: bytes)
        func branch(_ variant: String) throws -> EncryptedSyncRecord {
            var collection = original.collection
            var yaml = original.yaml, revision = original.sourceRevisionID
            if action == .favorites {
                collection = try collection.applying(.favorite(NodeFavorite(group: "Choice", node: "B", kind: "Direct"), enabled: true))
                collection = try collection.applying(.pin(PinnedNodeGroup(name: "Choice", kind: "Selector"), enabled: true))
            }
            if action == .yaml || action == .conflict { yaml.append(Data("\n# feedback \(variant)\n".utf8)); revision = UUID() }
            let document = LibrarySyncDocument(schemaVersion: 1, profileID: profileID, name: original.name, source: .local,
                sourceRevisionID: revision, yaml: yaml, subscriptionURL: nil, order: original.order, collection: collection)
            return try SyncRecordCipher.seal(document: action == .deletion ? nil : JSONEncoder().encode(document),
                version: SyncRecordVersion(profileID: profileID, revisionID: UUID()), parentRevisionID: base.version.revisionID,
                spaceID: opened.descriptor.spaceID, keyID: opened.descriptor.keyID, key: opened.key,
                clock: clock.incrementing(replicaID: UUID()))
        }
        try await transfer(branch("A"), gate: gate, uploaded: false)
        if action == .conflict { try await transfer(branch("B"), gate: gate, uploaded: false) }
        _ = try await inbound.applyPending()
        guard try SnapshotReader.activeConfiguration(in: root.appendingPathComponent("feedback-running")) == reference else { throw SnapshotError.contentMismatch }
    }
    private func transfer(_ record: EncryptedSyncRecord, gate: CloudSyncEventGate, uploaded: Bool) async throws {
        let asset = try CloudRecordCodec.prepare(record, directory: root.appendingPathComponent("feedback-assets"))
        defer { try? FileManager.default.removeItem(at: asset.assetURL) }
        if uploaded { try await gate.uploaded(asset.record) } else { try await gate.receive(asset.record) }
    }
}

extension VeluneAppModel {
    func receiveSyntheticFeedback(_ action: SyntheticFeedbackAction) async {
        guard SyntheticLibraryFeedback.enabled, let library, let root = feedbackRoot,
              let id = feedbackRunningReference?.profileID ?? selectedID else { return }
        _ = await perform { _ in
            if self.feedbackSession == nil {
                self.feedbackSession = try await SyntheticLibraryFeedback.make(library: library, root: root, profileID: id)
                self.feedbackRunningReference = self.feedbackSession?.reference
            }
            try await self.feedbackSession?.receive(action)
        }
    }
}
struct SyntheticLibraryFeedbackControls: View {
    @Environment(VeluneAppModel.self) private var model
    var body: some View {
        Section {
            Text("本机资料联动测试，不访问 iCloud 或建立隧道。").font(.footnote).foregroundStyle(.secondary)
            Button("接收收藏与固定更新") { Task { await model.receiveSyntheticFeedback(.favorites) } }.accessibilityIdentifier("feedback-favorites")
            Button("接收 YAML 新版本") { Task { await model.receiveSyntheticFeedback(.yaml) } }.accessibilityIdentifier("feedback-yaml")
            Button("接收删除") { Task { await model.receiveSyntheticFeedback(.deletion) } }.accessibilityIdentifier("feedback-delete")
            Button("接收并发版本") { Task { await model.receiveSyntheticFeedback(.conflict) } }.accessibilityIdentifier("feedback-conflict")
        }.disabled(model.isBusy || (model.selectedID == nil && model.feedbackRunningReference == nil))
    }
}
#endif
