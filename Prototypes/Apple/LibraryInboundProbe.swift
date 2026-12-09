import CryptoKit
import Foundation

enum LibraryInboundProbe {
    static func run() async -> String {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("velune-inbound-probe-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        do {
            let validator = try CoreProfileValidator(directory: root.appendingPathComponent("validation"))
            let secrets = KeychainProfileSecrets(service: "dev.velune.prototype.inbound." + UUID().uuidString)
            let a = try ProfileLibrary(root: root.appendingPathComponent("a"), secrets: secrets, fetcher: SubscriptionDownloader(), validator: validator)
            let b = try ProfileLibrary(root: root.appendingPathComponent("b"), secrets: secrets, fetcher: SubscriptionDownloader(), validator: validator)
            let account = try SyncAccountIdentity(containerIdentifier: "iCloud.dev.velune.prototype", accountRecordName: "synthetic-inbound-owner")
            let key = SymmetricKey(size: .bits256)
            let opened = OpenedSyncSpace(account: account, descriptor: try SyncSpaceDescriptor.create(account: account, key: key), key: key)
            let aStore = try SyncOutboxStore(root: root.appendingPathComponent("as"), scope: opened.descriptor.scope)
            let bStore = try SyncOutboxStore(root: root.appendingPathComponent("bs"), scope: opened.descriptor.scope)
            let ai = try LibraryInboundCoordinator(library: a, store: aStore, opened: opened)
            let bi = try LibraryInboundCoordinator(library: b, store: bStore, opened: opened)
            let profile = try await a.importLocal(name: "Initial", content: Data("rules:\n  - MATCH,DIRECT\n".utf8))
            try await a.enableSyncScope(opened, enrolling: [profile.id]); try await b.enableSyncScope(opened, enrolling: [])
            let first = try await flush(a, store: aStore, inbound: ai, opened: opened, root: root)
            let firstAsset = try CloudRecordCodec.prepare(first, directory: root.appendingPathComponent("assets"))
            try await CloudSyncEventGate(store: bStore).receive(firstAsset.record)
            guard try await bi.validatePendingCandidates() == 1 else { return "等待密钥的候选未恢复校验" }
            _ = try await ai.applyPending(); _ = try await bi.applyPending()
            guard try await b.records().first?.id == profile.id else { return "远端资料未恢复" }
            try await a.rename(profile.id, to: "A edit"); try await b.rename(profile.id, to: "B edit")
            let ar = try await flush(a, store: aStore, inbound: ai, opened: opened, root: root)
            let br = try await flush(b, store: bStore, inbound: bi, opened: opened, root: root)
            try await receive(br, store: aStore, inbound: ai, root: root); try await receive(ar, store: bStore, inbound: bi, root: root)
            let appliedA = try await ai.applyPending(), appliedB = try await bi.applyPending()
            let aRecords = try await a.records(), bRecords = try await b.records()
            guard appliedA.conflictCopies == 1, appliedB.conflictCopies == 1,
                  aRecords.count == 2, aRecords.map(\.id) == bRecords.map(\.id), aRecords.map(\.name) == bRecords.map(\.name),
                  try await b.syncWorkProfileIDs(opened).isEmpty,
                  try await b.selectedProfileID() == nil else { return "远端并发副本未收敛或产生回写" }
            try await receive(ar, store: bStore, inbound: bi, root: root)
            guard try await bi.applyPending().appliedProfiles == 0 else { return "远端重放重复应用" }
            return "远端恢复、因果时钟、冲突副本与重放通过"
        } catch { return "远端应用验证失败（\(String(reflecting: type(of: error)))）" }
    }
    private static func receive(_ record: EncryptedSyncRecord, store: SyncOutboxStore, inbound: LibraryInboundCoordinator, root: URL) async throws {
        let asset = try CloudRecordCodec.prepare(record, directory: root.appendingPathComponent("assets"))
        defer { try? FileManager.default.removeItem(at: asset.assetURL) }
        try await CloudSyncEventGate(store: store, ingestor: inbound).receive(asset.record)
    }
    private static func flush(_ library: ProfileLibrary, store: SyncOutboxStore, inbound: LibraryInboundCoordinator, opened: OpenedSyncSpace, root: URL) async throws -> EncryptedSyncRecord {
        let outbound = try LibrarySyncCoordinator(library: library, store: store, opened: opened)
        _ = try await outbound.runOnce()
        guard let record = try await store.pendingRecords().first else { throw LibrarySyncError.invalidExport }
        let asset = try CloudRecordCodec.prepare(record, directory: root.appendingPathComponent("assets"))
        defer { try? FileManager.default.removeItem(at: asset.assetURL) }
        try await CloudSyncEventGate(store: store, ingestor: inbound).uploaded(asset.record)
        _ = try await outbound.runOnce()
        return record
    }
}
