import Foundation
import Testing
@testable import VeluneConfiguration

struct LocalResourceAttachmentTests {
    private func binding(id: UUID = UUID(), revision: UUID = UUID(), source: String = "synthetic source") throws -> LocalResourceAttachmentBinding {
        try LocalResourceAttachmentBinding(profileID: id, sourceRevisionID: revision, source: Data(source.utf8))
    }
    private func resource(_ value: String = "synthetic content", letter: String = "a") -> SnapshotResource {
        SnapshotResource(filename: String(repeating: letter, count: 64) + ".dat", content: Data(value.utf8))
    }
    private func root() -> URL { FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString) }

    @Test func durableRoundTripUsesFixedIdentifiersAndExactSourceBinding() async throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let binding = try binding(), value = resource()
        let store = LocalResourceAttachmentStore(root: root)
        #expect(try await store.load(for: binding) == nil)
        let first = try await store.save([value], for: binding, replacing: nil)
        let reopened = LocalResourceAttachmentStore(root: root)
        #expect(try await reopened.load(for: binding) == first)
        let differentRevision = try self.binding(id: binding.profileID)
        let differentDigest = try self.binding(id: binding.profileID, revision: binding.sourceRevisionID, source: "changed")
        #expect(try await reopened.load(for: differentRevision) == nil)
        #expect(try await reopened.load(for: differentDigest) == nil)
        let attrs = try FileManager.default.attributesOfItem(atPath: root.appendingPathComponent("objects").appendingPathComponent(first.revisionID.uuidString).appendingPathComponent(value.filename).path)
        #expect((attrs[.posixPermissions] as? NSNumber)?.intValue == 0o600)
    }
    @Test func replacementRequiresMatchingAttachmentRevisionAndRetainsOldOnFailure() async throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let binding = try binding(), store = LocalResourceAttachmentStore(root: root)
        let first = try await store.save([resource()], for: binding, replacing: nil)
        await #expect(throws: LocalResourceAttachmentError.revisionConflict) { try await store.save([resource("new")], for: binding, replacing: nil) }
        #expect(try await store.load(for: binding) == first)
        let second = try await store.save([resource("new")], for: binding, replacing: first.revisionID)
        #expect(second.revisionID != first.revisionID && second.resources == [resource("new")])
        await #expect(throws: LocalResourceAttachmentError.revisionConflict) { try await store.save([resource("late")], for: binding, replacing: first.revisionID) }
        #expect(try await store.load(for: binding) == second)
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("objects").path).count == 1)
    }
    @Test func invalidIdentifiersDuplicatesEmptyAndLimitsDoNotPublish() async throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let binding = try binding(), store = LocalResourceAttachmentStore(root: root)
        for resources in [[], [resource(),resource()], [SnapshotResource(filename: "../escape",content: Data([1]))], [resource("")], [resource(letter: "Z")]] as [[SnapshotResource]] {
            await #expect(throws: (any Error).self) { try await store.save(resources, for: binding, replacing: nil) }
        }
        let small = LocalResourceAttachmentStore(root: root, maximumBytes: 3)
        await #expect(throws: LocalResourceAttachmentError.exceedsLimit) { try await small.save([resource("1234")], for: binding, replacing: nil) }
        #expect(try await store.load(for: binding) == nil)
        #expect(throws: LocalResourceAttachmentError.self) { try LocalResourceAttachmentBinding(profileID: UUID(), sourceRevisionID: UUID(), source: Data()) }
    }
    @Test func globalCapacityNeverSilentlyEvictsOtherProfiles() async throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let firstBinding = try binding(), secondBinding = try binding()
        let store = LocalResourceAttachmentStore(root: root, maximumBytes: 6, maximumProfiles: 1)
        let first = try await store.save([resource("123")], for: firstBinding, replacing: nil)
        await #expect(throws: LocalResourceAttachmentError.exceedsLimit) { try await store.save([resource("123")], for: secondBinding, replacing: nil) }
        let countAllowed = LocalResourceAttachmentStore(root: root, maximumBytes: 6)
        await #expect(throws: LocalResourceAttachmentError.exceedsLimit) { try await countAllowed.save([resource("1234")], for: secondBinding, replacing: nil) }
        #expect(try await store.load(for: firstBinding) == first)
        let second = try await countAllowed.save([resource("123")], for: secondBinding, replacing: nil)
        #expect(try await countAllowed.load(for: secondBinding) == second)
    }
    @Test func corruptBytesAndManifestCannotBecomeValidAttachments() async throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let binding = try binding(), store = LocalResourceAttachmentStore(root: root), value = resource()
        let first = try await store.save([value], for: binding, replacing: nil)
        let file = root.appendingPathComponent("objects").appendingPathComponent(first.revisionID.uuidString).appendingPathComponent(value.filename)
        try Data(repeating: 120, count: value.content.count).write(to: file)
        await #expect(throws: LocalResourceAttachmentError.invalidContent) { try await store.load(for: binding) }
        let pointer = root.appendingPathComponent("pointers").appendingPathComponent(binding.profileID.uuidString + ".json")
        var json = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: pointer)) as? [String: Any])
        json["schemaVersion"] = 99; try JSONSerialization.data(withJSONObject: json).write(to: pointer)
        await #expect(throws: LocalResourceAttachmentError.invalidContent) { try await store.load(for: binding) }
        await #expect(throws: (any Error).self) { try await store.cleanup() }
        #expect(FileManager.default.fileExists(atPath: file.path))
    }
    @Test func symlinkResourceAndStorageDirectoriesAreRejected() async throws {
        let root = root(), outside = self.root().appendingPathComponent("outside")
        defer { try? FileManager.default.removeItem(at: root); try? FileManager.default.removeItem(at: outside.deletingLastPathComponent()) }
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        let binding = try binding(), store = LocalResourceAttachmentStore(root: root), value = resource()
        let first = try await store.save([value], for: binding, replacing: nil)
        let file = root.appendingPathComponent("objects").appendingPathComponent(first.revisionID.uuidString).appendingPathComponent(value.filename)
        let target = outside.appendingPathComponent("secret"); try value.content.write(to: target)
        try FileManager.default.removeItem(at: file); try FileManager.default.createSymbolicLink(at: file, withDestinationURL: target)
        await #expect(throws: LocalResourceAttachmentError.invalidContent) { try await store.load(for: binding) }
        let linkedRoot = root.appendingPathComponent("linked")
        try FileManager.default.createSymbolicLink(at: linkedRoot, withDestinationURL: outside)
        let linked = LocalResourceAttachmentStore(root: linkedRoot)
        await #expect(throws: LocalResourceAttachmentError.invalidContent) { try await linked.save([value], for: binding, replacing: nil) }
        #expect(!FileManager.default.fileExists(atPath: outside.appendingPathComponent("objects").path))
        #expect(try Data(contentsOf: target) == value.content)
    }
    @Test func cleanupPrunesOnlyExplicitlyStaleBindingsAndUUIDOrphans() async throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let store = LocalResourceAttachmentStore(root: root), firstBinding = try binding(), secondBinding = try binding()
        _ = try await store.save([resource()], for: firstBinding, replacing: nil)
        let second = try await store.save([resource()], for: secondBinding, replacing: nil)
        let orphan = root.appendingPathComponent("objects").appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: orphan, withIntermediateDirectories: false)
        let unrelated = root.appendingPathComponent("objects").appendingPathComponent("do-not-touch")
        try FileManager.default.createDirectory(at: unrelated, withIntermediateDirectories: false)
        try await store.prune(validBindings: [secondBinding])
        #expect(try await store.load(for: firstBinding) == nil)
        #expect(try await store.load(for: secondBinding) == second)
        #expect(!FileManager.default.fileExists(atPath: orphan.path) && FileManager.default.fileExists(atPath: unrelated.path))
        try await store.remove(profileID: secondBinding.profileID)
        #expect(try await store.load(for: secondBinding) == nil)
        #expect(FileManager.default.fileExists(atPath: unrelated.path))
    }
    @Test func sourceRevisionReplacementAndExplicitPruneNeverReuseOldBytes() async throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let store = LocalResourceAttachmentStore(root: root), oldBinding = try binding()
        let first = try await store.save([resource("old")], for: oldBinding, replacing: nil)
        let nextBinding = try binding(id: oldBinding.profileID)
        await #expect(throws: LocalResourceAttachmentError.revisionConflict) { try await store.save([resource("new")], for: nextBinding, replacing: nil) }
        let second = try await store.save([resource("new")], for: nextBinding, replacing: first.revisionID)
        #expect(try await store.load(for: oldBinding) == nil)
        await #expect(throws: LocalResourceAttachmentError.revisionConflict) { try await store.save([resource("late old source")], for: oldBinding, replacing: nil) }
        await #expect(throws: LocalResourceAttachmentError.revisionConflict) { try await store.save([resource("late old source")], for: oldBinding, replacing: first.revisionID) }
        #expect(try await store.load(for: nextBinding) == second)
        let changedDigest = try binding(id: nextBinding.profileID, revision: nextBinding.sourceRevisionID, source: "changed digest")
        try await store.prune(validBindings: [changedDigest])
        #expect(try await store.load(for: nextBinding) == nil)
    }
    @Test func realResourceCountFileAndAggregateBudgetsAreEnforcedBeforeWriting() async throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let store = LocalResourceAttachmentStore(root: root), binding = try binding()
        let tooMany = (0...SnapshotResources.maximumCount).map { SnapshotResource(filename: String(format: "%064x", $0) + ".dat", content: Data([1])) }
        await #expect(throws: LocalResourceAttachmentError.invalidContent) { try await store.save(tooMany, for: binding, replacing: nil) }
        let large = Data(repeating: 1, count: SnapshotResources.maximumFileSize)
        let overFile = SnapshotResource(filename: resource().filename, content: large + Data([1]))
        await #expect(throws: LocalResourceAttachmentError.invalidContent) { try await store.save([overFile], for: binding, replacing: nil) }
        let countForOverTotal = SnapshotResources.maximumTotalSize / SnapshotResources.maximumFileSize + 1
        let overTotal = (0..<countForOverTotal).map { SnapshotResource(filename: String(format: "%064x", $0) + ".dat", content: large) }
        await #expect(throws: LocalResourceAttachmentError.invalidContent) { try await store.save(overTotal, for: binding, replacing: nil) }
        #expect(!FileManager.default.fileExists(atPath: root.path))
    }
    @Test func concurrentInitialSelectionsPublishExactlyOneCompleteRevision() async throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let store = LocalResourceAttachmentStore(root: root), binding = try binding(), value = resource()
        let successes = await withTaskGroup(of: Bool.self, returning: Int.self) { group in
            for _ in 0..<2 {
                group.addTask {
                    do { _ = try await store.save([value], for: binding, replacing: nil); return true }
                    catch LocalResourceAttachmentError.revisionConflict { return false }
                    catch { Issue.record(error); return false }
                }
            }
            var count = 0; for await success in group { if success { count += 1 } }; return count
        }
        #expect(successes == 1)
        #expect(try await store.load(for: binding)?.resources == [value])
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("objects").path).count == 1)
    }
    @Test func failedPointerPublicationRetainsOldAttachmentAndRemovesUnpublishedObject() async throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let store = LocalResourceAttachmentStore(root: root), binding = try binding()
        let first = try await store.save([resource()], for: binding, replacing: nil)
        let pointers = root.appendingPathComponent("pointers")
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: pointers.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: pointers.path) }
        await #expect(throws: (any Error).self) { try await store.save([resource("cannot publish")], for: binding, replacing: first.revisionID) }
        #expect(try await store.load(for: binding) == first)
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("objects").path).count == 1)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: pointers.path)
        let pending = pointers.appendingPathComponent(UUID().uuidString + ".pending")
        try Data("interrupted metadata".utf8).write(to: pending)
        try await store.cleanup()
        #expect(!FileManager.default.fileExists(atPath: pending.path))
        #expect(try await store.load(for: binding) == first)
    }
    @Test func cancelledSaveCannotReplaceExistingPointer() async throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let store = LocalResourceAttachmentStore(root: root), binding = try binding()
        let first = try await store.save([resource()], for: binding, replacing: nil)
        let gate = AttachmentCancellationGate()
        let operation = Task {
            await gate.wait()
            return try await store.save([resource("cancelled")], for: binding, replacing: first.revisionID)
        }
        operation.cancel(); await gate.open()
        do { _ = try await operation.value; Issue.record("取消请求仍保存附件") } catch is CancellationError {}
        #expect(try await store.load(for: binding) == first)
    }
}
private actor AttachmentCancellationGate {
    private var ready = false
    private var waiter: CheckedContinuation<Void, Never>?
    func wait() async { if ready { return }; await withCheckedContinuation { waiter = $0 } }
    func open() { ready = true; waiter?.resume(); waiter = nil }
}
