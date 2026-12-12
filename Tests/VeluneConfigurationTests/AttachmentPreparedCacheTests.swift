import Foundation
import Testing
@testable import VeluneConfiguration

struct AttachmentPreparedCacheTests {
    private let source = Data("synthetic source".utf8)
    private let yaml = Data("rules: ['MATCH,DIRECT']".utf8)
    private func root() -> URL { FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString) }
    private func save(_ cache: PreparedProfileCache, profileID: UUID, revision: UUID, attachment: UUID? = nil,
                      guardPublication: (@Sendable () async throws -> Void)? = nil) async throws -> PreparedProfile {
        try await cache.save(profileID: profileID, sourceRevisionID: revision, source: source, yaml: yaml, resources: [],
                             catalog: nil, catalogAvailability: .unavailable, localAttachmentRevisionID: attachment,
                             validatePublication: guardPublication)
    }
    @Test func legacyCacheRemainsReadableOnlyWithNoAttachmentIdentity() async throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let cache = PreparedProfileCache(root: root), id = UUID(), revision = UUID()
        let first = try await save(cache, profileID: id, revision: revision)
        let reopened = PreparedProfileCache(root: root)
        #expect(try await reopened.load(profileID: id, sourceRevisionID: revision, source: source)?.snapshot == first.snapshot)
        #expect(try await reopened.load(profileID: id, sourceRevisionID: revision, source: source, localAttachmentRevisionID: UUID()) == nil)
        let pointer = root.appendingPathComponent("pointers").appendingPathComponent(id.uuidString + ".json")
        let record = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: pointer)) as? [String: Any])
        #expect(record["schemaVersion"] as? Int == 1 && record["localAttachmentRevisionID"] == nil)
    }
    @Test func attachmentCacheRequiresExactRevisionAndUsesVersionTwo() async throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let cache = PreparedProfileCache(root: root), id = UUID(), revision = UUID(), attachment = UUID()
        let first = try await save(cache, profileID: id, revision: revision, attachment: attachment)
        let reopened = PreparedProfileCache(root: root)
        #expect(first.localAttachmentRevisionID == attachment)
        #expect(try await reopened.load(profileID: id, sourceRevisionID: revision, source: source) == nil)
        #expect(try await reopened.load(profileID: id, sourceRevisionID: revision, source: source, localAttachmentRevisionID: UUID()) == nil)
        #expect(try await reopened.load(profileID: id, sourceRevisionID: revision, source: source, localAttachmentRevisionID: attachment)?.snapshot == first.snapshot)
        #expect(try await reopened.isCurrent(profileID: id, sourceRevisionID: revision, source: source, snapshotRevisionID: first.snapshot.revisionID, localAttachmentRevisionID: attachment))
        #expect(try await reopened.isCurrent(profileID: id, sourceRevisionID: revision, source: source, snapshotRevisionID: first.snapshot.revisionID) == false)
        let pointer = root.appendingPathComponent("pointers").appendingPathComponent(id.uuidString + ".json")
        var record = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: pointer)) as? [String: Any])
        #expect(record["schemaVersion"] as? Int == 2)
        record["schemaVersion"] = 1; try JSONSerialization.data(withJSONObject: record).write(to: pointer)
        await #expect(throws: PreparationCacheError.invalidEntry) { try await reopened.load(profileID: id, sourceRevisionID: revision, source: source, localAttachmentRevisionID: attachment) }
    }
    @Test func failedPublicationGuardPreservesPreviousPreparedVersion() async throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let cache = PreparedProfileCache(root: root), id = UUID(), revision = UUID(), attachment = UUID()
        let first = try await save(cache, profileID: id, revision: revision, attachment: attachment)
        await #expect(throws: ProfileResourceFailure.attachmentChanged) {
            try await save(cache, profileID: id, revision: revision, attachment: UUID(), guardPublication: { throw ProfileResourceFailure.attachmentChanged })
        }
        #expect(try await cache.load(profileID: id, sourceRevisionID: revision, source: source, localAttachmentRevisionID: attachment)?.snapshot == first.snapshot)
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("objects").path).count == 1)
    }
    @Test func delayedPublicationCannotOverwriteNewerCompleteCache() async throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let cache = PreparedProfileCache(root: root), id = UUID(), revision = UUID(), attachment = UUID()
        let gate = AttachmentPublicationGate()
        let old = Task { try await save(cache, profileID: id, revision: revision, attachment: attachment, guardPublication: { await gate.hold() }) }
        await gate.waitUntilHeld()
        let newer = try await save(cache, profileID: id, revision: revision, attachment: UUID())
        await gate.release()
        do { _ = try await old.value; Issue.record("旧准备任务覆盖了新缓存") } catch is CancellationError {}
        #expect(try await cache.load(profileID: id, sourceRevisionID: revision, source: source, localAttachmentRevisionID: newer.localAttachmentRevisionID)?.snapshot == newer.snapshot)
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("objects").path).count == 1)
    }
    @Test func cancelledPublicationLeavesPreviousPointerUntouched() async throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let cache = PreparedProfileCache(root: root), id = UUID(), revision = UUID()
        let first = try await save(cache, profileID: id, revision: revision)
        let gate = AttachmentPublicationGate()
        let operation = Task { try await save(cache, profileID: id, revision: revision, attachment: UUID(), guardPublication: { await gate.hold() }) }
        await gate.waitUntilHeld(); operation.cancel(); await gate.release()
        do { _ = try await operation.value; Issue.record("取消候选仍被发布") } catch is CancellationError {}
        #expect(try await cache.load(profileID: id, sourceRevisionID: revision, source: source)?.snapshot == first.snapshot)
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("objects").path).count == 1)
    }
    @Test func pointerWriteFailureLeavesOldCacheReadable() async throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let cache = PreparedProfileCache(root: root), id = UUID(), revision = UUID()
        let first = try await save(cache, profileID: id, revision: revision)
        let pointers = root.appendingPathComponent("pointers")
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: pointers.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: pointers.path) }
        await #expect(throws: (any Error).self) { try await save(cache, profileID: id, revision: revision, attachment: UUID()) }
        #expect(try await cache.load(profileID: id, sourceRevisionID: revision, source: source)?.snapshot == first.snapshot)
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("objects").path).count == 1)
    }
    @Test func interruptedMetadataIsCleanedWithoutRemovingCurrentCache() async throws {
        let root = root(); defer { try? FileManager.default.removeItem(at: root) }
        let cache = PreparedProfileCache(root: root), id = UUID(), revision = UUID()
        let first = try await save(cache, profileID: id, revision: revision)
        let pointers = root.appendingPathComponent("pointers")
        let pending = pointers.appendingPathComponent(UUID().uuidString + ".pending")
        try Data("partial metadata".utf8).write(to: pending)
        let unrelated = pointers.appendingPathComponent("keep.pending")
        try Data("keep".utf8).write(to: unrelated)
        try await cache.cleanup()
        #expect(!FileManager.default.fileExists(atPath: pending.path) && FileManager.default.fileExists(atPath: unrelated.path))
        #expect(try await cache.load(profileID: id, sourceRevisionID: revision, source: source)?.snapshot == first.snapshot)
    }
}
private actor AttachmentPublicationGate {
    private var continuation: CheckedContinuation<Void, Never>?
    private var waiter: CheckedContinuation<Void, Never>?
    func hold() async { await withCheckedContinuation { continuation = $0; waiter?.resume(); waiter = nil } }
    func waitUntilHeld() async { if continuation != nil { return }; await withCheckedContinuation { waiter = $0 } }
    func release() { continuation?.resume(); continuation = nil }
}
