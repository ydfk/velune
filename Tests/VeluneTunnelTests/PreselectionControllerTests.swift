import Foundation
import Testing
@testable import VeluneTunnel

private actor IntentProvider: RoutingModeProviding {
    private var value: PendingRoutingIntent?
    private var failing = false
    private var blockedProfile: UUID?
    private var continuation: CheckedContinuation<PendingRoutingIntent?, any Error>?
    private var waiter: CheckedContinuation<Void, Never>?
    func fail() { failing = true }
    func block(_ id: UUID) { blockedProfile = id }
    func waitForEntry() async { if continuation != nil { return }; await withCheckedContinuation { waiter = $0 } }
    func answer(_ intent: PendingRoutingIntent?) { continuation?.resume(returning: intent); continuation = nil }
    func pending(_ profileID: UUID) async throws -> PendingRoutingIntent? {
        if blockedProfile == profileID {
            blockedProfile = nil
            return try await withCheckedThrowingContinuation { continuation = $0; waiter?.resume(); waiter = nil }
        }
        return value
    }
    func queue(_ profileID: UUID, preparation: RoutingPreparationIdentity, group: String, node: String) throws -> PendingRoutingIntent {
        if failing { throw DeviceRoutingStoreError.coordinationUnavailable }
        value = PendingRoutingIntent(preparation: preparation, selections: [group: RoutingNodeChoice(node: node, nodeType: "Direct", groupType: "Selector")])
        return value!
    }
    func preferences(_ profileID: UUID) -> DeviceRoutingPreferences? { DeviceRoutingPreferences(mode: .rule) }
    func queueMode(_ profileID: UUID, preparation: RoutingPreparationIdentity, mode: ProxyMode) throws -> PendingRoutingIntent {
        if failing { throw DeviceRoutingStoreError.coordinationUnavailable }
        let saved = PendingRoutingIntent(preparation: preparation, selections: value?.selections ?? [:], mode: mode)
        value = saved
        return saved
    }
    func clear(_ profileID: UUID, expectedID: UUID) throws {
        guard !failing, value?.id == expectedID else { throw DeviceRoutingStoreError.staleIntent }
        value = nil
    }
}

@Suite(.timeLimit(.minutes(1))) @MainActor
struct PreselectionControllerTests {
    @Test func disabledOrFailedQueueCannotPretendNewIntentWasSaved() async {
        let provider = IntentProvider(), model = PreselectionController(), id = UUID()
        let identity = RoutingPreparationIdentity(sourceRevisionID: UUID(), yaml: Data("prepared".utf8))
        model.attach(provider)
        await model.bind(profileID: id, preparation: identity)
        await model.queue(group: "Choice", node: "B")
        #expect(model.pending == nil)
        model.setEnabled(true)
        await model.queue(group: "Choice", node: "B")
        let savedID = model.pending?.id
        #expect(model.pending?.selections["Choice"]?.node == "B")
        await provider.fail()
        await model.queue(group: "Choice", node: "A")
        #expect(model.pending?.id == savedID)
        #expect(model.failure != nil)
        #expect(!model.saving)
    }

    @Test func selectingModeKeepsChoicesAndOnlyShowsConfirmedWrites() async {
        let provider = IntentProvider(), model = PreselectionController()
        model.attach(provider)
        await model.bind(profileID: UUID(), preparation: RoutingPreparationIdentity(sourceRevisionID: UUID(), yaml: Data("source".utf8)))
        #expect(model.preferences?.mode == .rule)
        await model.queueMode(.global)
        #expect(model.pending == nil)
        model.setEnabled(true)
        await model.queue(group: "Choice", node: "B")
        await model.queueMode(.global)
        #expect(model.pending?.mode == .global && model.pending?.selections["Choice"]?.node == "B")
        await provider.fail()
        await model.queueMode(.direct)
        #expect(model.pending?.mode == .global && model.failure != nil)
    }

    @Test func oldReadCannotPopulateNewProfileAndStalePreparationBlocksQueue() async {
        let provider = IntentProvider(), model = PreselectionController(), first = UUID(), second = UUID()
        let identity = RoutingPreparationIdentity(sourceRevisionID: UUID(), yaml: Data("first".utf8))
        model.attach(provider); model.setEnabled(true)
        await provider.block(first)
        let old = Task { await model.bind(profileID: first, preparation: identity) }
        await provider.waitForEntry()
        await model.bind(profileID: second, preparation: identity)
        await provider.answer(PendingRoutingIntent(preparation: identity))
        await old.value
        #expect(model.profileID == second)
        #expect(model.pending == nil)
        await model.queue(group: "Choice", node: "B")
        let changed = RoutingPreparationIdentity(sourceRevisionID: UUID(), yaml: Data("second".utf8))
        await model.bind(profileID: second, preparation: changed)
        #expect(model.stale)
        #expect(!model.canQueue)
        #expect(model.canClear)
        await model.clear()
        #expect(model.pending == nil)
    }
}
