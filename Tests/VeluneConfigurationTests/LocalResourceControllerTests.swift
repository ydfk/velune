import Foundation
import Testing
@testable import VeluneConfiguration

@MainActor private final class LocalControllerFixture: LocalResourceProviding, ProfileResourceProviding {
    let binding = try! LocalResourceAttachmentBinding(profileID:UUID(),sourceRevisionID:UUID(),source:Data("source".utf8))
    let requirement = LocalResourceRequirement(id:String(repeating:"a",count:64)+".dat",kind:.rule,name:"Local",relativePath:"rules.yaml",maximumSize:100)
    var revision: UUID?
    var file: LocalResourceAttachmentFile?
    var preparedID: UUID?
    var failure: ProfileResourceFailure?
    var invalidReply = false
    var reads = 0, saves = 0
    var holdNext = false
    private var held: CheckedContinuation<Void,Never>?
    private var waiter: CheckedContinuation<Void,Never>?
    var inventory: LocalResourceInventory {
        let state = LocalResourceAttachmentState(binding:binding,storedRevisionID:revision,matchingRevisionID:revision,files:file.map { [$0] } ?? [])
        return LocalResourceInventory(state:state,requirements:[requirement],preparedRevisionID:preparedID,preparedAt:preparedID.map { _ in Date() })
    }
    func waitUntilHeld() async { if held != nil { return }; await withCheckedContinuation { waiter = $0 } }
    func release() { held?.resume(); held = nil }
    func localResourceInventory(profileID:UUID,expectedSourceRevision:UUID) async throws -> LocalResourceInventory {
        reads += 1
        if holdNext { holdNext = false; await withCheckedContinuation { held = $0; waiter?.resume(); waiter = nil } }
        if let failure { throw failure }
        if invalidReply { return LocalResourceInventory(state:inventory.state,requirements:[],preparedRevisionID:UUID(),preparedAt:Date()) }
        return inventory
    }
    func saveLocalResource(_ resource:SnapshotResource,binding:LocalResourceAttachmentBinding,replacing expectedRevisionID:UUID?) async throws -> LocalResourceInventory {
        saves += 1
        if let failure { throw failure }
        guard expectedRevisionID == revision else { throw ProfileResourceFailure.attachmentChanged }
        revision = UUID(); preparedID = nil
        file = LocalResourceAttachmentFile(resourceID:resource.filename,byteCount:resource.content.count,digest:SnapshotReader.digest(resource.content))
        return inventory
    }
    func saveLocalResources(_ resources:[SnapshotResource],binding:LocalResourceAttachmentBinding,replacing expectedRevisionID:UUID?) async throws -> LocalResourceInventory {
        try await saveLocalResource(resources[0],binding:binding,replacing:expectedRevisionID)
    }
    func removeLocalResources(binding:LocalResourceAttachmentBinding,expectedRevisionID:UUID) async throws -> LocalResourceInventory {
        if let failure { throw failure }; revision = nil; file = nil; preparedID = nil; return inventory
    }
    func resourceInventory(profileID:UUID,expectedSourceRevision:UUID) async throws -> ProfileResourceInventory { throw ProfileResourceFailure.unavailable }
    func refreshResources(profileID:UUID,expectedSourceRevision:UUID) async throws -> ProfileResourceInventory {
        if let failure { throw failure }; preparedID = UUID()
        return ProfileResourceInventory(profileID:profileID,sourceRevisionID:expectedSourceRevision,preparedRevisionID:preparedID,preparedAt:Date(),preparedYAMLDigest:String(repeating:"a",count:64),entries:[])
    }
}
@MainActor struct LocalResourceControllerTests {
    private let url = URL(fileURLWithPath:"/synthetic/selected.yaml")
    private func model(_ fixture:LocalControllerFixture) async -> LocalResourceController {
        let model = LocalResourceController(provider:fixture,preparation:fixture,reader:{ _,_ in Data("payload".utf8) })
        await model.bind(profileID:fixture.binding.profileID,sourceRevisionID:fixture.binding.sourceRevisionID); return model
    }
    @Test func savePrepareRemoveHaveSeparateVerifiedStates() async throws {
        let fixture = LocalControllerFixture(), model = await model(fixture)
        #expect(model.inventory?.missing.count == 1)
        let selection = try #require(model.selection(for:fixture.requirement))
        #expect(await model.selectFile(url,selection:selection))
        #expect(model.inventory?.preparedAt == nil && model.notice?.contains("仍需准备") == true)
        #expect(await model.prepare()); #expect(model.inventory?.preparedAt != nil && model.notice?.contains("资源已准备") == true)
        #expect(await model.remove()); #expect(model.inventory?.missing.count == 1 && model.inventory?.preparedAt == nil)
    }
    @Test func staleFileSelectionNeverReadsOrWritesAfterReload() async throws {
        let fixture = LocalControllerFixture(), model = await model(fixture)
        let selection = try #require(model.selection(for:fixture.requirement)); await model.reload()
        #expect(await model.selectFile(url,selection:selection) == false && fixture.saves == 0)
        #expect(model.failure?.contains("选择期间") == true)
    }
    @Test func sourceAndAttachmentChangesClearDataWithDifferentRecovery() async throws {
        let fixture = LocalControllerFixture(), model = await model(fixture)
        fixture.failure = .attachmentChanged; await model.reload()
        #expect(model.inventory == nil && model.readAt == nil && !model.stale)
        fixture.failure = nil; await model.reload(); #expect(model.inventory != nil)
        fixture.failure = .sourceChanged; await model.reload()
        #expect(model.stale && model.inventory == nil)
        let count = fixture.reads; fixture.failure = nil; await model.reload(); #expect(fixture.reads == count)
    }
    @Test func genericFailureRetainsLastReadAndInvalidReadyReplyCannotPublish() async throws {
        let fixture = LocalControllerFixture(), model = await model(fixture)
        let old = model.inventory, date = model.readAt
        fixture.failure = .unavailable; await model.reload()
        #expect(model.inventory == old && model.readAt == date && model.failure != nil)
        fixture.failure = nil; fixture.invalidReply = true; await model.reload()
        #expect(model.inventory == old && model.readAt == date && model.notice == nil && model.failure != nil)
    }
    @Test func closedPageCannotPublishLateUncooperativeRead() async throws {
        let fixture = LocalControllerFixture(), model = await model(fixture), old = model.readAt
        fixture.holdNext = true
        let read = Task { await model.reload() }; await fixture.waitUntilHeld()
        model.close(); fixture.release(); await read.value
        #expect(model.readAt == old && !model.busy)
    }
    @Test func cancelledFileReadDrainsAndCannotSaveSelectedBytes() async throws {
        let fixture = LocalControllerFixture()
        let gate = LocalReaderGate()
        let model = LocalResourceController(provider:fixture,preparation:fixture,reader:{ _,_ in await gate.read() })
        await model.bind(profileID:fixture.binding.profileID,sourceRevisionID:fixture.binding.sourceRevisionID)
        let selection = try #require(model.selection(for:fixture.requirement))
        let save = Task { await model.selectFile(url,selection:selection) }; await gate.waitUntilHeld()
        model.cancel(); await gate.release(); #expect(await save.value == false && fixture.saves == 0)
        #expect(model.notice == nil && model.failure?.contains("取消") == true)
    }
}
private actor LocalReaderGate {
    private var continuation: CheckedContinuation<Data,Never>?
    private var waiter: CheckedContinuation<Void,Never>?
    func read() async -> Data { await withCheckedContinuation { continuation = $0; waiter?.resume(); waiter = nil } }
    func waitUntilHeld() async { if continuation != nil { return }; await withCheckedContinuation { waiter = $0 } }
    func release() { continuation?.resume(returning:Data("ignored cancellation".utf8)); continuation = nil }
}
