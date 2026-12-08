import Foundation
import Testing
@testable import VeluneConfiguration

private actor ControlledCollectionStore: NodeCollectionStoring {
    var blockedID: UUID?
    private var pending: CheckedContinuation<NodeCollectionSnapshot, any Error>?
    private var waiter: CheckedContinuation<Void, Never>?
    private var values: [UUID: NodeCollectionSnapshot] = [:]
    private var rejectSave = false

    func block(_ id: UUID) { blockedID = id }
    func failSave() { rejectSave = true }
    func nodeCollection(for profileID: UUID) async throws -> NodeCollectionSnapshot {
        if blockedID == profileID {
            blockedID = nil
            return try await withCheckedThrowingContinuation { pending = $0; waiter?.resume(); waiter = nil }
        }
        return values[profileID] ?? NodeCollectionSnapshot(profileID: profileID)
    }
    func updateNodeCollection(for profileID: UUID, edit: NodeCollectionEdit) throws -> NodeCollectionSnapshot {
        if rejectSave { throw NodeCollectionError.unavailable }
        let updated = try (values[profileID] ?? NodeCollectionSnapshot(profileID: profileID)).applying(edit)
        values[profileID] = updated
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
