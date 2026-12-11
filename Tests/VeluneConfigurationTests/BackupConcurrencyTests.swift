import Foundation
import Testing
@testable import VeluneConfiguration
@testable import VeluneSync

private actor PausedBackupValidator: ProfileValidating, BackupProfileValidating {
    private var continuation: CheckedContinuation<Void, Never>?
    private var waiter: CheckedContinuation<Void, Never>?
    func validate(_ content: Data) {}
    func validateForBackupRestore(_ content: Data) async -> BackupValidationResult {
        await withCheckedContinuation { continuation = $0; waiter?.resume(); waiter = nil }
        return .ready
    }
    func wait() async { if continuation != nil { return }; await withCheckedContinuation { waiter = $0 } }
    func answer() { continuation?.resume(); continuation = nil }
}
private actor BackupCompletionGate {
    private var continuation: CheckedContinuation<Void, Never>?
    private var waiter: CheckedContinuation<Void, Never>?
    func pause() async { await withCheckedContinuation { continuation = $0; waiter?.resume(); waiter = nil } }
    func wait() async { if continuation != nil { return }; await withCheckedContinuation { waiter = $0 } }
    func answer() { continuation?.resume(); continuation = nil }
}

struct BackupConcurrencyTests {
    @Test(arguments: [true, false]) func scopeChangeRejectsOnlyRequestedSyncEnrollment(joining: Bool) async throws {
        let validator = PausedBackupValidator(), f = try InboundFixture(bValidator: validator)
        defer { f.remove() }
        let profile = try await f.a.importLocal(name: "Archive", content: f.yaml)
        let archive = try await f.a.backupArchive(selecting: [profile.id])
        try await f.b.enableSyncScope(f.opened, enrolling: [])
        let binding = try #require(await f.b.activeSyncBinding())
        let request = try BackupRestoreRequest(archive: archive, selectedIDs: [profile.id], joinCurrentSync: joining, expectedBinding: binding)
        let work = Task { try await f.b.restoreBackup(request) }
        await validator.wait(); try await f.b.disableSyncScope(expected: binding); await validator.answer()
        if joining {
            await #expect(throws: BackupError.scopeChanged) { try await work.value }
            #expect(try await f.b.records().isEmpty)
        } else {
            #expect(try await work.value.joinedSync == false)
            #expect(try await f.b.records().count == 1)
        }
    }
    @Test func cancelledRestoreLeavesNoProfilesAndServiceAcceptsNextOperation() async throws {
        let validator = PausedBackupValidator(), f = try InboundFixture(bValidator: validator)
        defer { f.remove() }
        let profile = try await f.a.importLocal(name: "Archive", content: f.yaml)
        let archive = try await f.a.backupArchive(selecting: [profile.id]), service = BackupService(library: f.b)
        let work = Task { try await service.restore(archive, selecting: [profile.id], joinCurrentSync: false, expectedBinding: nil) }
        await validator.wait()
        await #expect(throws: BackupError.busy) { try await service.export(selecting: [profile.id], password: "velune test fixture") }
        work.cancel(); await validator.answer()
        await #expect(throws: CancellationError.self) { try await work.value }
        #expect(try await service.sources().profiles.isEmpty)
        #expect(try await f.b.pendingSyncChanges().isEmpty)
        // 只读 sources 不经过忙碌门禁；必须再次恢复，确认取消已真正释放操作。
        let retry = Task { try await service.restore(archive, selecting: [profile.id], joinCurrentSync: false, expectedBinding: nil) }
        await validator.wait(); await validator.answer()
        let restored = try await retry.value
        #expect(restored.profileIDs.count == 1)
        #expect(try await service.sources().profiles.map(\.id) == restored.profileIDs)
    }
    @Test @MainActor func cancellationAfterCommitKeepsSuccessAndDrainsRefreshCallback() async throws {
        let f = try InboundFixture(); defer { f.remove() }
        let profile = try await f.a.importLocal(name: "Archive", content: f.yaml)
        let archive = try await f.a.backupArchive(selecting: [profile.id])
        let file = f.root.appendingPathComponent("backup.velunebackup")
        try BackupCipher.seal(archive.encoded(), password: "velune test fixture").write(to: file)
        let gate = BackupCompletionGate()
        let controller = BackupController(service: BackupService(library: f.b)) { await gate.pause() }
        await controller.loadSources(); await controller.read(file, password: "velune test fixture")
        let restoring = Task { await controller.restore(selecting: [profile.id], joinCurrentSync: false) }
        await gate.wait()
        #expect(controller.phase == .restored && controller.isBusy)
        var cancelReturned = false
        let cancelling = Task { await controller.cancel(); cancelReturned = true }
        for _ in 0..<1000 {
            if controller.isStopping { break }
            await Task.yield()
        }
        #expect(controller.isStopping && !cancelReturned)
        #expect(controller.result?.profileIDs.count == 1)
        await gate.answer(); await restoring.value; await cancelling.value
        #expect(controller.phase == .restored && !controller.isBusy && !controller.isStopping)
        #expect(try await f.b.records().count == 1)
    }
}
