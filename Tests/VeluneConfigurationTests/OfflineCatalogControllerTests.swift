import Foundation
import Testing
@testable import VeluneConfiguration

private actor CatalogFixtureProvider: ProfilePreparationProviding {
    private var stored: [UUID: PreparedProfile] = [:]
    private var blockedID: UUID?
    private var continuation: CheckedContinuation<PreparedProfile?, any Error>?
    private var waiter: CheckedContinuation<Void, Never>?
    private var shouldFail = false

    func block(_ id: UUID) { blockedID = id }
    func fail() { shouldFail = true }
    func waitForEntry() async {
        if continuation != nil { return }
        await withCheckedContinuation { waiter = $0 }
    }
    func answer(_ value: PreparedProfile?) { continuation?.resume(returning: value); continuation = nil }
    func cachedProfile(_ profileID: UUID) async throws -> PreparedProfile? {
        if blockedID == profileID {
            blockedID = nil
            return try await withCheckedThrowingContinuation { continuation = $0; waiter?.resume(); waiter = nil }
        }
        return stored[profileID]
    }
    func prepareProfile(_ profileID: UUID, force: Bool) throws -> PreparationOutcome {
        if shouldFail { throw PreparationCacheError.invalidEntry }
        let profile = PreparedProfile(snapshot: RuntimeSnapshot(profileID: profileID, yaml: Data("synthetic".utf8)),
            sourceRevisionID: UUID(), preparedAt: Date(), catalog: OfflineNodeCatalog(mode: "rule", groups: []),
            catalogAvailability: .available)
        stored[profileID] = profile
        return PreparationOutcome(profile: profile)
    }
}

@Suite(.timeLimit(.minutes(1))) @MainActor
struct OfflineCatalogControllerTests {
    @Test func preparationFailurePreservesPreviouslyConfirmedCatalog() async {
        let provider = CatalogFixtureProvider(), controller = OfflineCatalogController(), id = UUID()
        controller.attach(provider)
        await controller.bind(id)
        await controller.refresh()
        let revision = controller.prepared?.snapshot.revisionID
        #expect(revision != nil)
        await provider.fail()
        await controller.refresh()
        #expect(controller.prepared?.snapshot.revisionID == revision)
        #expect(controller.failure != nil)
        #expect(!controller.preparing)
    }

    @Test func lateCacheReadCannotPopulateDifferentProfile() async {
        let provider = CatalogFixtureProvider(), controller = OfflineCatalogController(), first = UUID(), second = UUID()
        controller.attach(provider)
        await provider.block(first)
        let request = Task { await controller.bind(first) }
        await provider.waitForEntry()
        await controller.bind(second)
        let wrong = PreparedProfile(snapshot: RuntimeSnapshot(profileID: first, yaml: Data("synthetic".utf8)),
            sourceRevisionID: UUID(), preparedAt: Date(), catalog: nil, catalogAvailability: .unavailable)
        await provider.answer(wrong)
        await request.value
        #expect(controller.profileID == second)
        #expect(controller.prepared == nil)
    }
}
