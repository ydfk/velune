import Foundation
import Testing
@testable import VeluneConfiguration

private actor ControlledCollectionStore: NodeCollectionStoring {
    var blockedID: UUID?
    private var pending: CheckedContinuation<NodeCollectionSnapshot, any Error>?
    private var waiter: CheckedContinuation<Void, Never>?
    private var values: [UUID: NodeCollectionSnapshot] = [:]
    private var rejectSave = false
    private var savePaused = false
    private var saveReply: CheckedContinuation<Void, Never>?
    private var saveWaiter: CheckedContinuation<Void, Never>?
    private var removed = Set<UUID>()
    func replace(_ value: NodeCollectionSnapshot) { values[value.profileID] = value }
    func remove(_ id: UUID) { removed.insert(id) }
    func pauseSave() { savePaused = true }
    func waitForSave() async { if saveReply != nil { return }; await withCheckedContinuation { saveWaiter = $0 } }
    func releaseSave() { saveReply?.resume(); saveReply = nil; savePaused = false }

    func block(_ id: UUID) { blockedID = id }
    func failSave() { rejectSave = true }
    func nodeCollection(for profileID: UUID) async throws -> NodeCollectionSnapshot {
        if removed.contains(profileID) { throw ProfileLibraryError.notFound }
        if blockedID == profileID {
            blockedID = nil
            return try await withCheckedThrowingContinuation { pending = $0; waiter?.resume(); waiter = nil }
        }
        return values[profileID] ?? NodeCollectionSnapshot(profileID: profileID)
    }
    func updateNodeCollection(for profileID: UUID, edit: NodeCollectionEdit) async throws -> NodeCollectionSnapshot {
        if rejectSave { throw NodeCollectionError.unavailable }
        let updated = try (values[profileID] ?? NodeCollectionSnapshot(profileID: profileID)).applying(edit)
        values[profileID] = updated
        if savePaused { await withCheckedContinuation { saveReply = $0; saveWaiter?.resume(); saveWaiter = nil } }
        return updated
    }
    func waitForEntry() async {
        if pending != nil { return }
        await withCheckedContinuation { waiter = $0 }
    }
    func answer(_ snapshot: NodeCollectionSnapshot) { pending?.resume(returning: snapshot); pending = nil }
}

@Suite(.timeLimit(.minutes(1))) @MainActor
struct NodeCollectionControllerTests {
    @Test func oldProfileReplyCannotPopulateNewProfile() async {
        let store = ControlledCollectionStore(), controller = NodeCollectionController()
        controller.attach(store)
        let oldID = UUID(), newID = UUID()
        await store.block(oldID)
        let old = Task { await controller.bind(oldID) }
        await store.waitForEntry()
        await controller.bind(newID)
        await store.answer(NodeCollectionSnapshot(profileID: oldID))
        await old.value
        #expect(controller.snapshot?.profileID == newID)
        #expect(controller.canEdit)
    }

    @Test func failedSavePreservesConfirmedFavoritesAndReportsError() async {
        let store = ControlledCollectionStore(), controller = NodeCollectionController()
        controller.attach(store)
        await controller.bind(UUID())
        let a = NodeFavorite(group: "Choice", node: "A", kind: "Direct")
        await controller.apply(.favorite(a, enabled: true))
        #expect(controller.snapshot?.favorites == [a])
        await store.failSave()
        await controller.apply(.favorite(a, enabled: false))
        #expect(controller.snapshot?.favorites == [a])
        #expect(controller.failure != nil)
        #expect(!controller.saving)
    }

    @Test func wrongProfileSnapshotIsRejectedAndCannotBeEdited() async {
        let store = ControlledCollectionStore(), controller = NodeCollectionController()
        let id = UUID()
        controller.attach(store)
        await store.block(id)
        let pending = Task { await controller.bind(id) }
        await store.waitForEntry()
        await store.answer(NodeCollectionSnapshot(profileID: UUID()))
        await pending.value
        #expect(controller.snapshot == nil)
        #expect(controller.failure != nil)
        #expect(!controller.canEdit)
        await controller.bind(nil)
        #expect(controller.failure == nil)
    }
}


extension NodeCollectionControllerTests {
    @Test func refreshKeepsVisibleSnapshotAndLateReplyCannotPopulateDifferentProfile() async throws {
        let store = ControlledCollectionStore(), controller = NodeCollectionController(), id = UUID(), other = UUID()
        let original = try NodeCollectionSnapshot(profileID: id).applying(.favorite(NodeFavorite(group: "Choice", node: "A", kind: "Direct"), enabled: true))
        await store.replace(original)
        controller.attach(store); await controller.bind(id)
        await store.block(id)
        let reading = Task { await controller.refresh() }
        await store.waitForEntry()
        #expect(controller.snapshot == original && !controller.loading && controller.refreshing)
        await controller.bind(other)
        await store.answer(original); await reading.value
        #expect(controller.snapshot?.profileID == other && !controller.refreshing)
    }
    @Test func refreshDuringSaveReadsLatestAfterSaveAcknowledgement() async throws {
        let store = ControlledCollectionStore(), controller = NodeCollectionController(), id = UUID()
        controller.attach(store); await controller.bind(id)
        await store.pauseSave()
        let saving = Task { await controller.apply(.favorite(NodeFavorite(group: "Choice", node: "A", kind: "Direct"), enabled: true)) }
        await store.waitForSave()
        let latest = try NodeCollectionSnapshot(profileID: id).applying(.pin(PinnedNodeGroup(name: "New group", kind: "Selector"), enabled: true))
        await store.replace(latest)
        await controller.refresh()
        #expect(controller.saving)
        await store.releaseSave(); await saving.value
        #expect(controller.snapshot == latest && !controller.saving && !controller.refreshing)
    }
    @Test func refreshRequestedDuringInitialReadDoesNotLoseNewerValue() async throws {
        let store = ControlledCollectionStore(), controller = NodeCollectionController(), id = UUID()
        controller.attach(store); await store.block(id)
        let binding = Task { await controller.bind(id) }
        await store.waitForEntry()
        let latest = try NodeCollectionSnapshot(profileID: id).applying(.favorite(NodeFavorite(group: "Choice", node: "B", kind: "Direct"), enabled: true))
        await store.replace(latest); await controller.refresh()
        await store.answer(NodeCollectionSnapshot(profileID: id)); await binding.value
        #expect(controller.snapshot == latest && controller.canEdit)
    }
    @Test func removedProfileClearsVisibleCollectionAndDisablesEdits() async {
        let store = ControlledCollectionStore(), controller = NodeCollectionController(), id = UUID()
        controller.attach(store); await controller.bind(id)
        await store.remove(id); await controller.refresh()
        #expect(controller.snapshot == nil && !controller.canEdit && controller.failure != nil)
    }
}
