import CryptoKit
import Foundation
import Testing
@testable import VeluneConfiguration
@testable import VeluneSync

struct LibrarySyncManagerTests {
    @Test func disabledResumeAndDeferredFactoryDoNotInspectCloud() async throws {
        let m = try ManagerFixture(); defer { m.f.remove() }
        let lazy = DeferredLibrarySyncManager(library: m.f.a) { m.manager }
        #expect(try await lazy.resume().phase == .disabled)
        #expect(try await lazy.refresh().phase == .disabled)
        #expect(await m.directory.reads == 0)
        #expect(await m.control.starts == 0)
    }
    @Test func cancelledRestoreCannotResolveDeferredCloudFactory() async throws {
        let m = try ManagerFixture(); defer { m.f.remove() }
        try await m.f.a.enableSyncScope(m.f.opened, enrolling: [])
        let calls = ManagerFactoryCalls()
        let lazy = DeferredLibrarySyncManager(library: m.f.a) { calls.add(); return m.manager }
        let restoring = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await lazy.resume()
        }
        await #expect(throws: CancellationError.self) { try await restoring.value }
        #expect(calls.count == 0)
        #expect(await m.directory.reads == 0)
        _ = try await lazy.disable()
    }
    @Test func explicitEnrollmentQueuesOnlyChosenProfilesAndManualSyncConfirmsActualReceipts() async throws {
        let m = try ManagerFixture(); defer { m.f.remove() }
        let a = try await m.f.a.importLocal(name: "Chosen", content: m.f.yaml)
        let local = try await m.f.a.importLocal(name: "Device only", content: m.f.yaml)
        try await m.f.a.select(local.id)
        #expect(try await m.manager.inspect().phase == .readyToJoin)
        #expect(await m.control.starts == 0)
        let enabled = try await m.manager.join(enrolling: [a.id])
        #expect(enabled.phase == .enabled && enabled.queued == 1)
        #expect(enabled.lastCheckedAt == nil)
        let synced = try await m.manager.synchronize()
        #expect(synced.queued == 0 && synced.localPending == 0 && !synced.hasPendingWork)
        #expect(synced.lastCheckedAt != nil && synced.issue == nil)
        #expect(try await m.f.a.selectedProfileID() == local.id)
        #expect(try await m.f.a.syncMembership(for: local.id) == nil)
        try await m.f.a.rename(a.id, to: "Changed")
        #expect(try await m.manager.refresh().queued == 1)
        #expect(await m.control.syncs == 1)
        _ = try await m.manager.disable()
        #expect(try await m.f.a.activeSyncBinding() == nil)
        #expect(try await m.f.a.syncMembership(for: a.id) != nil)
        #expect(try await m.f.a.records().count == 2)
    }
    @Test func spaceCreationIsExplicitAndSavesKeyBeforePublishing() async throws {
        let m = try ManagerFixture(existing: false); defer { m.f.remove() }
        let profile = try await m.f.a.importLocal(name: "New", content: m.f.yaml)
        #expect(try await m.manager.inspect().phase == .needsCreation)
        #expect(await m.directory.creates == 0)
        #expect(try await m.manager.create(enrolling: [profile.id]).phase == .enabled)
        #expect(await m.directory.creates == 1)
        #expect(await m.directory.keys.count == 1)
        _ = try await m.manager.disable()
    }
    @Test func waitingKeyNeverCreatesReplacementAndCanResumeAfterArrival() async throws {
        let m = try ManagerFixture(); defer { m.f.remove() }
        await m.directory.removeKeys()
        #expect(try await m.manager.inspect().phase == .waitingForKey)
        #expect(await m.directory.creates == 0)
        #expect(await m.control.starts == 0)
        try await m.directory.addKey(m.f.opened.key, for: m.f.opened.descriptor.reference(account: m.f.opened.account))
        #expect(try await m.manager.inspect().phase == .readyToJoin)
        #expect(try await m.manager.join(enrolling: []).phase == .enabled)
        _ = try await m.manager.disable()
    }
    @Test func wrongKeyIsReportedWithoutCreatingNewSpaceOrStartingTransport() async throws {
        let m = try ManagerFixture(); defer { m.f.remove() }
        try await m.directory.addKey(SymmetricKey(size: .bits256), for: m.f.opened.descriptor.reference(account: m.f.opened.account))
        await #expect(throws: SyncBootstrapError.keyMismatch) { try await m.manager.inspect() }
        #expect(await m.manager.state().issue == .keyMismatch)
        #expect(await m.directory.creates == 0)
        #expect(await m.control.starts == 0)
    }
    @Test func stoppingPendingStartDrainsItBeforeClearingActiveScope() async throws {
        let m = try ManagerFixture(); defer { m.f.remove() }
        _ = try await m.manager.inspect()
        await m.control.armStart()
        let starting = Task { try await m.manager.join(enrolling: []) }
        await m.control.waitForStart()
        #expect(try await m.f.a.activeSyncBinding() != nil)
        #expect(try await m.manager.disable().phase == .disabled)
        await #expect(throws: CancellationError.self) { try await starting.value }
        #expect(try await m.f.a.activeSyncBinding() == nil)
        #expect(await m.manager.state().phase == .disabled)
        #expect(await m.control.stops == 1)
    }
    @Test func accountSwitchKeepsOldProfilesForeignUntilExplicitNewEnrollment() async throws {
        let m = try ManagerFixture(); defer { m.f.remove() }
        let profile = try await m.f.a.importLocal(name: "Old account", content: m.f.yaml)
        _ = try await m.manager.inspect(); _ = try await m.manager.join(enrolling: [profile.id])
        let oldBinding = try #require(await m.f.a.activeSyncBinding())
        let account = try SyncAccountIdentity(containerIdentifier: m.f.opened.account.containerIdentifier, accountRecordName: "other-owner")
        let key = SymmetricKey(size: .bits256)
        let opened = OpenedSyncSpace(account: account, descriptor: try SyncSpaceDescriptor.create(account: account, key: key), key: key)
        await m.directory.switchAccount(opened)
        let status = try await m.manager.inspect()
        #expect(status.phase == .readyToJoin)
        #expect(status.profiles.first?.kind == .otherSpace)
        #expect(try await m.f.a.activeSyncBinding() == nil)
        #expect(try await m.f.a.syncMembership(for: profile.id)?.binding == oldBinding)
        _ = try await m.manager.join(enrolling: [])
        #expect(try await m.f.a.activeSyncBinding()?.accountStorageID == account.storageID)
        #expect(try await m.manager.synchronize().queued == 0)
        _ = try await m.manager.disable()
    }
    @Test func quotaStatusRetainsPendingWorkAndDoesNotInventSuccessfulCheck() async throws {
        let m = try ManagerFixture(); defer { m.f.remove() }
        let profile = try await m.f.a.importLocal(name: "Pending", content: m.f.yaml)
        _ = try await m.manager.inspect(); _ = try await m.manager.join(enrolling: [profile.id])
        await m.control.setIssue(.quotaExceeded)
        let failed = try await m.manager.synchronize()
        #expect(failed.issue == .quota && failed.hasPendingWork && failed.lastCheckedAt == nil)
        #expect(await m.control.syncs == 1)
        await m.control.setIssue(nil)
        let recovered = try await m.manager.synchronize()
        #expect(recovered.issue == nil && !recovered.hasPendingWork && recovered.lastCheckedAt != nil)
        _ = try await m.manager.disable()
    }
    @MainActor @Test func foregroundRefreshBeforeAttachCannotSkipPersistentConsentRestore() async throws {
        let m = try ManagerFixture(); defer { m.f.remove() }
        try await m.f.a.enableSyncScope(m.f.opened, enrolling: [])
        let controller = SyncSettingsController()
        await controller.refresh()
        #expect(!controller.isBusy && controller.state.phase == .unavailable)
        controller.attach(m.manager)
        await controller.resume()
        #expect(controller.state.phase == .enabled)
        #expect(await m.control.starts == 1)
        await controller.disable()
    }
    @MainActor @Test func controllerStopCannotBeOverwrittenByLateStartResult() async throws {
        let m = try ManagerFixture(); defer { m.f.remove() }
        let controller = SyncSettingsController()
        controller.attach(m.manager)
        await controller.inspect()
        await m.control.armStart()
        let starting = Task { await controller.join(enrolling: []) }
        await m.control.waitForStart()
        await controller.disable()
        await starting.value
        #expect(controller.state.phase == .disabled && !controller.isBusy)
        #expect(try await m.f.a.activeSyncBinding() == nil)
    }
    @Test func missingExistingSpaceCannotBeSilentlyRecreated() async throws {
        let m = try ManagerFixture(); defer { m.f.remove() }
        _ = try await m.manager.inspect(); _ = try await m.manager.join(enrolling: [])
        let old = try await m.f.a.activeSyncBinding()
        await m.directory.clearDescriptor()
        await #expect(throws: SyncManagementIssue.spaceMissing) { try await m.manager.inspect() }
        #expect(try await m.f.a.activeSyncBinding() == old)
        #expect(await m.directory.creates == 0)
        #expect(await m.manager.state().issue == .spaceMissing)
        _ = try await m.manager.disable()
    }
    @Test func moreProfilesThanQueueCapacityDrainInBoundedBatches() async throws {
        let m = try ManagerFixture(); defer { m.f.remove() }
        var ids: [UUID] = []
        for index in 0...SyncOutboxStore.maximumRecords {
            ids.append(try await m.f.a.importLocal(name: "Profile \(index)", content: m.f.yaml).id)
        }
        _ = try await m.manager.inspect()
        let joined = try await m.manager.join(enrolling: ids)
        #expect(joined.queued == SyncOutboxStore.maximumRecords)
        #expect(joined.localPending == ids.count && joined.issue == .queueFull)
        let result = try await m.manager.synchronize()
        #expect(!result.hasPendingWork && result.issue == nil)
        #expect(await m.control.syncs == 2)
        _ = try await m.manager.disable()
    }
    @Test func resumeRestoresOnlyPreviouslyEnabledMatchingSpace() async throws {
        let m = try ManagerFixture(); defer { m.f.remove() }
        _ = try await m.manager.inspect(); _ = try await m.manager.join(enrolling: [])
        let otherControl = ManagerTransportControl(), root = m.f.root
        let restored = LibrarySyncManager(library: m.f.a, bootstrap: SyncBootstrapCoordinator(directory: m.directory, vault: m.directory),
            root: root.appendingPathComponent("resume-outbox")) { store, inbound in
                ManagerTransport(control: otherControl, store: store, inbound: inbound, root: root.appendingPathComponent("resume-assets"))
            }
        #expect(try await restored.resume().phase == .enabled)
        #expect(await otherControl.starts == 1)
        _ = try await m.manager.disable(); _ = try await restored.disable()
    }
}

private final class ManagerFactoryCalls: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func add() { lock.withLock { value += 1 } }
    var count: Int { lock.withLock { value } }
}
