import CryptoKit
import Foundation
import SwiftData
import Testing
@testable import VeluneConfiguration
@testable import VeluneSync

private actor PausedQueueReader: LocalSyncQueueReading {
    private let value: LocalSyncQueueReport
    private var continuation: CheckedContinuation<Void, Never>?
    private var waiter: CheckedContinuation<Void, Never>?
    init(_ value: LocalSyncQueueReport) { self.value = value }
    func inspect() async -> LocalSyncQueueReport {
        await withCheckedContinuation { continuation = $0; waiter?.resume(); waiter = nil }; return value
    }
    func wait() async { if continuation != nil { return }; await withCheckedContinuation { waiter = $0 } }
    func answer() { continuation?.resume(); continuation = nil }
}

struct LocalSyncQueueTests {
    private func otherSpace() throws -> OpenedSyncSpace {
        let account = try SyncAccountIdentity(containerIdentifier: "iCloud.dev.velune.prototype", accountRecordName: "other-owner")
        let key = SymmetricKey(size: .bits256)
        return OpenedSyncSpace(account: account, descriptor: try SyncSpaceDescriptor.create(account: account, key: key), key: key)
    }
    @Test func oldSpaceIncludesLaterEditsAndDeletionWithoutCountingFrozenChangesTwice() async throws {
        let f = try InboundFixture(); defer { f.remove() }
        let a = try await f.a.importLocal(name: "Old edit", content: f.yaml)
        let b = try await f.a.importLocal(name: "Old deletion", content: f.yaml)
        _ = try await f.a.importLocal(name: "Unenrolled local", content: f.yaml)
        try await f.a.select(a.id); try await f.a.enableSyncScope(f.opened, enrolling: [a.id, b.id])
        let first = try #require(await f.a.prepareSyncExport(for: a.id, opened: f.opened))
        _ = try await f.a.prepareSyncExport(for: b.id, opened: f.opened)
        #expect(try await f.a.localQueueInventory().namespaces.first?.laterChanges == 0)
        try await f.a.rename(a.id, to: "Later local name")
        _ = try await f.a.remove(b.id)
        let binding = try #require(await f.a.activeSyncBinding())
        try await f.a.disableSyncScope(expected: binding)
        let current = try otherSpace(); try await f.a.enableSyncScope(current, enrolling: [])
        let transportRoot = f.root.appendingPathComponent("inventory-outbox")
        let store = try SyncOutboxStore(root: transportRoot, scope: f.opened.descriptor.scope)
        try await store.enqueue(first.encrypted)
        let before = try await f.a.frozenPayloadsForQueueTest()
        let report = try await LocalSyncQueueService(library: f.a, root: transportRoot).inspect()
        #expect(report.isComplete && report.frozen == 2 && report.frozenBytes > 0)
        #expect(report.namespaces.count == 2)
        let old = try #require(report.namespaces.first { !$0.isCurrent })
        #expect(old.library?.memberships == 2 && old.library?.laterChanges == 2 && old.library?.laterDeletions == 1)
        #expect(old.library?.queued == 2 && old.transport?.counts?.queued == 1)
        #expect(try await f.a.selectedProfileID() == a.id)
        #expect(try await f.a.activeSyncBinding()?.spaceID == current.descriptor.spaceID)
        #expect(try await f.a.frozenPayloadsForQueueTest() == before)
        #expect(try await store.pendingRecords() == [first.encrypted])
    }
    @Test func confirmedAndRetiredLeasesContinueConsumingGlobalSlots() async throws {
        let f = try InboundFixture(); defer { f.remove() }
        let a = try await f.a.importLocal(name: "Confirmed", content: f.yaml)
        let b = try await f.a.importLocal(name: "Retired", content: f.yaml)
        try await f.a.enableSyncScope(f.opened, enrolling: [a.id, b.id])
        let exported = try #require(await f.a.prepareSyncExport(for: a.id, opened: f.opened))
        _ = try await f.a.prepareSyncExport(for: b.id, opened: f.opened)
        _ = try await f.a.confirmSyncUpload(SyncUploadReceipt(version: exported.encrypted.version, fingerprint: exported.fingerprint), opened: f.opened)
        try await f.a.setRetiredForQueueTest(b.id)
        let value = try await f.a.localQueueInventory()
        #expect(value.frozen == 2 && value.namespaces[0].confirmed == 1 && value.namespaces[0].retired == 1)
        #expect(value.namespaces[0].laterChanges == 0)
    }
    @Test func orphanedFrozenWorkAndUnreadableTransportRootAreNotOmitted() async throws {
        let f = try InboundFixture(); defer { f.remove() }
        let a = try await f.a.importLocal(name: "Orphan", content: f.yaml)
        try await f.a.enableSyncScope(f.opened, enrolling: [a.id])
        _ = try await f.a.prepareSyncExport(for: a.id, opened: f.opened)
        let binding = try #require(await f.a.activeSyncBinding()); try await f.a.disableSyncScope(expected: binding)
        try await f.a.removeMembershipForQueueTest(a.id)
        let root = f.root.appendingPathComponent("not-a-directory"); try Data([1]).write(to: root)
        let value = try await LocalSyncQueueService(library: f.a, root: root).inspect()
        #expect(!value.isComplete && value.transportUnavailable && value.frozen == 1)
        #expect(value.namespaces.count == 1 && value.namespaces[0].library?.orphanedExports == 1)
        #expect(value.namespaces[0].library?.accountDigest == nil)
        #expect(try Data(contentsOf: root) == Data([1]))
    }
    @Test @MainActor func closingReaderDrainsWorkAndCannotPublishLateSnapshot() async throws {
        let f = try InboundFixture(); defer { f.remove() }
        let root = f.root.appendingPathComponent("absent")
        let value = try await LocalSyncQueueService(library: f.a, root: root).inspect()
        let reader = PausedQueueReader(value), controller = LocalSyncQueueController(service: reader)
        let work = Task { await controller.refresh() }; await reader.wait()
        let cancel = Task { await controller.cancel() }
        for _ in 0..<1000 { if controller.isStopping { break }; await Task.yield() }
        #expect(controller.isStopping && controller.isBusy)
        await reader.answer(); await work.value; await cancel.value
        #expect(controller.report == nil && !controller.isBusy && !controller.isStopping && !controller.failure)
        #expect(!FileManager.default.fileExists(atPath: root.path))
    }
}

private extension ProfileLibrary {
    func frozenPayloadsForQueueTest() throws -> [Data] { try syncExportRows().sorted { $0.profileID.uuidString < $1.profileID.uuidString }.map(\.payload) }
    func setRetiredForQueueTest(_ id: UUID) throws { try syncExportRows().first { $0.profileID == id }?.uploadState = "retired"; try save() }
    func removeMembershipForQueueTest(_ id: UUID) throws { if let row = try syncMembershipEntity(id) { context.delete(row); try save() } }
}
