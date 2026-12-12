import Foundation
import Testing
@testable import VeluneConfiguration

private func resourceState(_ id: UUID, revision: UUID, prepared: Bool = false) -> ProfileResourceInventory {
    ProfileResourceInventory(profileID: id, sourceRevisionID: revision, preparedRevisionID: prepared ? UUID() : nil,
        preparedAt: prepared ? Date() : nil, preparedYAMLDigest: prepared ? String(repeating: "a", count: 64) : nil, entries: [])
}
struct ResourceInventoryModelTests {
    @Test func metadataRejectsDuplicatesMissingFrozenCountAndUnexpectedBehavior() throws {
        let identifier = String(repeating: "a", count: 64) + ".dat"
        let descriptor = ResourceDescriptor(id: identifier, kind: .rule, name: "规则", sourceType: .inline, format: "yaml", behavior: "domain", declaredInlineCount: 1, preparedPayloadCount: nil)
        try ResourceMetadataCatalog(schemaVersion: 1, providers: [descriptor]).validate(prepared: false)
        #expect(throws: PreparationCacheError.invalidEntry) { try ResourceMetadataCatalog(schemaVersion: 1, providers: [descriptor, descriptor]).validate(prepared: false) }
        #expect(throws: PreparationCacheError.invalidEntry) { try ResourceMetadataCatalog(schemaVersion: 1, providers: [descriptor]).validate(prepared: true) }
        let bad = ResourceDescriptor(id: identifier, kind: .rule, name: "规则", sourceType: .inline, format: "yaml", behavior: "credential-secret", declaredInlineCount: 1, preparedPayloadCount: nil)
        #expect(!bad.isValid)
        let unsafe = ResourceDescriptor(id: identifier, kind: .rule, name: "a\u{202e}b", sourceType: .inline, format: "yaml", behavior: "domain", declaredInlineCount: 1, preparedPayloadCount: nil)
        #expect(unsafe.displayName == "a\\u{202e}b")
    }
    @Test func inventoryRequiresValidatedExternalFilesAndConsistentPreparationFields() throws {
        let descriptor = ResourceDescriptor(id: String(repeating: "a", count: 64) + ".dat", kind: .rule, name: "规则", sourceType: .http, format: "yaml", behavior: "domain", declaredInlineCount: nil, preparedPayloadCount: 2)
        let id = UUID(), revision = UUID(), preparedID = UUID(), date = Date()
        let absent = ProfileResourceInventory(profileID: id, sourceRevisionID: revision, preparedRevisionID: preparedID, preparedAt: date,
            preparedYAMLDigest: String(repeating: "a", count: 64), entries: [PreparedResourceEntry(descriptor: descriptor, file: nil)])
        #expect(throws: PreparationCacheError.invalidEntry) { try absent.validate() }
        let valid = ProfileResourceInventory(profileID: id, sourceRevisionID: revision, preparedRevisionID: preparedID, preparedAt: date,
            preparedYAMLDigest: String(repeating: "b", count: 64), entries: [PreparedResourceEntry(descriptor: descriptor, file: ResourceFileSummary(byteCount: 16, digest: String(repeating: "c", count: 64)))])
        try valid.validate()
        let partial = ProfileResourceInventory(profileID: id, sourceRevisionID: revision, preparedRevisionID: nil, preparedAt: date, preparedYAMLDigest: nil, entries: [])
        #expect(throws: PreparationCacheError.invalidEntry) { try partial.validate() }
    }
}
@MainActor private final class ResourceProviderFixture: ProfileResourceProviding {
    var value: ProfileResourceInventory
    var failure: ProfileResourceFailure?
    var blocked = false
    var calls = 0
    private var pending: CheckedContinuation<ProfileResourceInventory, any Error>?
    private var waiter: CheckedContinuation<Void, Never>?
    init(_ value: ProfileResourceInventory) { self.value = value }
    func resourceInventory(profileID: UUID, expectedSourceRevision: UUID) async throws -> ProfileResourceInventory { try await response() }
    func refreshResources(profileID: UUID, expectedSourceRevision: UUID) async throws -> ProfileResourceInventory { try await response() }
    private func response() async throws -> ProfileResourceInventory {
        calls += 1
        if blocked { blocked = false; return try await withCheckedThrowingContinuation { pending = $0; waiter?.resume(); waiter = nil } }
        if let failure { throw failure }; return value
    }
    func wait() async { if pending != nil { return }; await withCheckedContinuation { waiter = $0 } }
    func answer(_ value: ProfileResourceInventory) { pending?.resume(returning: value); pending = nil }
}
@Suite(.timeLimit(.minutes(1))) @MainActor struct ResourceInventoryControllerTests {
    @Test func failedRefreshRetainsLastReadWithoutAnnouncingUpdated() async {
        let id = UUID(), revision = UUID(), value = resourceState(UUID(), revision: UUID())
        let provider = ResourceProviderFixture(value), model = ProfileResourceController(provider: provider)
        provider.value = resourceState(id, revision: revision, prepared: true)
        await model.bind(profileID: id, sourceRevisionID: revision)
        let previous = model.inventory, read = model.readAt
        provider.failure = .downloadFailed; await model.refreshResources()
        #expect(model.inventory == previous && model.readAt == read && model.failure == .downloadFailed && !model.updated)
        provider.failure = nil; provider.value = resourceState(id, revision: revision, prepared: true); await model.refreshResources()
        #expect(model.updated && model.inventory?.preparedRevisionID != previous?.preparedRevisionID && !model.updating)
    }
    @Test func lateUpdateCannotPopulateNewProfileOrSourceRevision() async {
        let id = UUID(), revision = UUID(), next = UUID(), provider = ResourceProviderFixture(resourceState(UUID(), revision: UUID()))
        let model = ProfileResourceController(provider: provider)
        provider.value = resourceState(id, revision: revision); await model.bind(profileID: id, sourceRevisionID: revision)
        provider.blocked = true; let updating = Task { await model.refreshResources() }; await provider.wait()
        provider.value = resourceState(id, revision: next); await model.bind(profileID: id, sourceRevisionID: next)
        provider.answer(resourceState(id, revision: revision, prepared: true)); await updating.value
        #expect(model.sourceRevisionID == next && model.inventory?.sourceRevisionID == next && !model.updated)
    }
    @Test func closedViewAndWrongIdentityCannotPublishResults() async {
        let id = UUID(), revision = UUID(), provider = ResourceProviderFixture(resourceState(UUID(), revision: UUID()))
        let model = ProfileResourceController(provider: provider)
        await model.bind(profileID: id, sourceRevisionID: revision)
        #expect(model.failure == .sourceChanged && model.inventory == nil)
        provider.value = resourceState(id, revision: revision); await model.reload()
        provider.blocked = true; let task = Task { await model.refreshResources() }; await provider.wait()
        let count = provider.calls; await model.reload(); #expect(provider.calls == count)
        model.close(); provider.answer(resourceState(id, revision: revision, prepared: true)); await task.value
        #expect(!model.updated && !model.updating && !model.loading && model.inventory?.preparedAt == nil)
    }
}
