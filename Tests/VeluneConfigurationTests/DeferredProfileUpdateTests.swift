import Foundation
import Testing
@testable import VeluneConfiguration

private actor UpdateValidator: ProfileValidating, BackupProfileValidating {
    private var hold = false
    private var held: CheckedContinuation<Void, Never>?
    private var waiter: CheckedContinuation<Void, Never>?
    private(set) var offlineCalls = 0
    func holdNext() { hold = true }
    func waitUntilHeld() async { if held != nil { return }; await withCheckedContinuation { waiter = $0 } }
    func release() { held?.resume(); held = nil }
    func validate(_ content: Data) throws {
        guard content == Data("seed".utf8) else { throw ProfileResourceFailure.missingAttachment }
    }
    func validateForBackupRestore(_ content: Data) async throws -> BackupValidationResult {
        offlineCalls += 1
        if hold { hold = false; await withCheckedContinuation { held = $0; waiter?.resume(); waiter = nil } }
        guard !content.starts(with: Data("invalid".utf8)) else { throw ProfileLibraryError.invalidContent }
        return .needsResources
    }
}
private struct UpdateStrictValidator: ProfileValidating { func validate(_ content: Data) {} }
private actor UpdateFetcher: SubscriptionFetching {
    private var replies: [DownloadedSubscription] = []
    private var hold = false
    private var held: CheckedContinuation<Void, Never>?
    private var waiter: CheckedContinuation<Void, Never>?
    private(set) var etags: [String?] = []
    func enqueue(_ reply: DownloadedSubscription) { replies.append(reply) }
    func holdNext() { hold = true }
    func waitUntilHeld() async { if held != nil { return }; await withCheckedContinuation { waiter = $0 } }
    func release() { held?.resume(); held = nil }
    func fetch(_ url: URL, etag: String?) async throws -> DownloadedSubscription {
        etags.append(etag)
        guard !replies.isEmpty else { throw SubscriptionDownloadError.transport }
        let reply = replies.removeFirst()
        if hold { hold = false; await withCheckedContinuation { held = $0; waiter?.resume(); waiter = nil } }
        // 故意不理会取消，用来验证资料库在回执后自行检查取消。
        return reply
    }
}
private final class UpdateSecrets: ProfileSecretStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [UUID: URL] = [:]
    func saveSource(_ url: URL, for id: UUID) { lock.withLock { values[id] = url } }
    func source(for id: UUID) throws -> URL {
        try lock.withLock { guard let url = values[id] else { throw ProfileLibraryError.credentialsUnavailable }; return url }
    }
    func removeSource(for id: UUID) { lock.withLock { values[id] = nil } }
}
private struct UpdateFixture {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let fetcher = UpdateFetcher()
    let validator = UpdateValidator()
    let secrets = UpdateSecrets()
    let source = URL(string: "https://example.invalid/synthetic")!
    let library: ProfileLibrary
    init(strictOnly: Bool = false) throws {
        library = try ProfileLibrary(root: root, secrets: secrets, fetcher: fetcher,
                                     validator: strictOnly ? UpdateStrictValidator() : validator)
    }
    func seed(remote: Bool) async throws -> ProfileRecord {
        let content = Data("seed".utf8)
        if remote {
            await fetcher.enqueue(DownloadedSubscription(content: content, etag: "seed-etag"))
            return try await library.addSubscription(name: "Remote", url: source)
        }
        return try await library.importLocal(name: "Local", content: content)
    }
    func assertUnchanged(_ record: ProfileRecord, changes: [LibraryChangeToken]) async throws {
        #expect(try await library.records() == [record])
        #expect(try await library.content(for: record.id) == Data("seed".utf8))
        #expect(try await library.pendingSyncChanges() == changes)
    }
    func cleanup() { try? FileManager.default.removeItem(at: root) }
}

struct DeferredProfileUpdateTests {
    private let next = Data("pending-resource-revision".utf8)

    @Test func explicitLocalEditPersistsNewOriginalAndPreservesSelection() async throws {
        let f = try UpdateFixture(); defer { f.cleanup() }
        let first = try await f.seed(remote: false)
        try await f.library.select(first.id)
        let changes = try await f.library.pendingSyncChanges()
        await #expect(throws: ProfileResourceFailure.missingAttachment) {
            try await f.library.editLocal(first.id, content: next, expectedRevisionID: first.revisionID)
        }
        try await f.assertUnchanged(first, changes: changes)
        let saved = try await f.library.editLocal(first.id, content: next, expectedRevisionID: first.revisionID, allowUnpreparedResources: true)
        #expect(saved.id == first.id && saved.revisionID != first.revisionID && saved.source == .local)
        #expect(try await f.library.selectedProfileID() == first.id)
        #expect(try await f.library.pendingSyncChanges() != changes)
        let reopened = try ProfileLibrary(root: f.root, secrets: f.secrets, fetcher: f.fetcher, validator: f.validator)
        #expect(try await reopened.content(for: first.id) == next)
        #expect(try await reopened.records() == [saved])
    }

    @Test func explicitSubscriptionUpdateKeepsSourceAndConditionalFetchMetadata() async throws {
        let f = try UpdateFixture(); defer { f.cleanup() }
        let first = try await f.seed(remote: true), changes = try await f.library.pendingSyncChanges()
        await f.fetcher.enqueue(DownloadedSubscription(content: next, etag: "next-etag"))
        await #expect(throws: ProfileResourceFailure.missingAttachment) { try await f.library.updateSubscription(first.id) }
        try await f.assertUnchanged(first, changes: changes)
        let usage = SubscriptionUsage.parse("upload=3; download=5; total=100")
        await f.fetcher.enqueue(DownloadedSubscription(content: next, etag: "next-etag", usage: usage))
        let saved = try await f.library.updateSubscription(first.id, expectedRevisionID: first.revisionID, allowUnpreparedResources: true)
        #expect(saved.source == .subscription && saved.revisionID != first.revisionID && saved.usage?.used == 8)
        #expect(try f.secrets.source(for: first.id) == f.source)
        #expect(try await f.library.content(for: first.id) == next)
        #expect(await f.fetcher.etags == [nil, "seed-etag", "seed-etag"])
        #expect(try await f.library.pendingSyncChanges() != changes)
        await #expect(throws: ProfileLibraryError.remoteReadOnly) { try await f.library.editLocal(first.id, content: next, allowUnpreparedResources: true) }
    }

    @Test func offlineFailureOrUnavailableCapabilityNeverChangesExistingProfiles() async throws {
        for remote in [false, true] {
            for strictOnly in [false, true] {
                let f = try UpdateFixture(strictOnly: strictOnly); defer { f.cleanup() }
                let first = try await f.seed(remote: remote), changes = try await f.library.pendingSyncChanges()
                let invalid = Data("invalid-resource".utf8)
                let expected: ProfileLibraryError = strictOnly ? .deferredValidationUnavailable : .invalidContent
                await f.fetcher.enqueue(DownloadedSubscription(content: invalid))
                await #expect(throws: expected) {
                    if remote { return try await f.library.updateSubscription(first.id, allowUnpreparedResources: true) }
                    return try await f.library.editLocal(first.id, content: invalid, allowUnpreparedResources: true)
                }
                try await f.assertUnchanged(first, changes: changes)
            }
        }
    }

    @Test func cancellingHeldOfflineValidationPreservesContentAndSyncChanges() async throws {
        for remote in [false, true] {
            let f = try UpdateFixture(); defer { f.cleanup() }
            let first = try await f.seed(remote: remote), changes = try await f.library.pendingSyncChanges()
            await f.fetcher.enqueue(DownloadedSubscription(content: next))
            await f.validator.holdNext()
            let task = Task {
                if remote { return try await f.library.updateSubscription(first.id, allowUnpreparedResources: true) }
                return try await f.library.editLocal(first.id, content: next, allowUnpreparedResources: true)
            }
            await f.validator.waitUntilHeld(); task.cancel(); await f.validator.release()
            await #expect(throws: CancellationError.self) { try await task.value }
            try await f.assertUnchanged(first, changes: changes)
        }
    }

    @Test func lateValidatedEditOrDownloadCannotOverwriteNewerRevision() async throws {
        for remote in [false, true] {
            let f = try UpdateFixture(); defer { f.cleanup() }
            let first = try await f.seed(remote: remote)
            await f.fetcher.enqueue(DownloadedSubscription(content: Data("older".utf8)))
            await f.validator.holdNext()
            let stale = Task {
                if remote { return try await f.library.updateSubscription(first.id, allowUnpreparedResources: true) }
                return try await f.library.editLocal(first.id, content: Data("older".utf8), allowUnpreparedResources: true)
            }
            await f.validator.waitUntilHeld()
            await f.fetcher.enqueue(DownloadedSubscription(content: next))
            let saved: ProfileRecord
            if remote { saved = try await f.library.updateSubscription(first.id, allowUnpreparedResources: true) }
            else { saved = try await f.library.editLocal(first.id, content: next, allowUnpreparedResources: true) }
            let changes = try await f.library.pendingSyncChanges()
            await f.validator.release()
            await #expect(throws: ProfileLibraryError.revisionConflict) { try await stale.value }
            #expect(try await f.library.records() == [saved])
            #expect(try await f.library.content(for: first.id) == next)
            #expect(try await f.library.pendingSyncChanges() == changes)
        }
    }

    @Test func deletionDuringOfflineValidationCannotReviveLocalOrSubscription() async throws {
        for remote in [false, true] {
            let f = try UpdateFixture(); defer { f.cleanup() }
            let first = try await f.seed(remote: remote)
            await f.fetcher.enqueue(DownloadedSubscription(content: next))
            await f.validator.holdNext()
            let task = Task {
                if remote { return try await f.library.updateSubscription(first.id, allowUnpreparedResources: true) }
                return try await f.library.editLocal(first.id, content: next, allowUnpreparedResources: true)
            }
            await f.validator.waitUntilHeld()
            _ = try await f.library.remove(first.id)
            let tombstones = try await f.library.pendingSyncChanges()
            await f.validator.release()
            await #expect(throws: ProfileLibraryError.notFound) { try await task.value }
            #expect(try await f.library.records().isEmpty)
            #expect(try await f.library.pendingSyncChanges() == tombstones)
        }
    }

    @Test func staleExpectedRevisionStopsBeforeDownloadAndNotModifiedNeverClaimsReadiness() async throws {
        let f = try UpdateFixture(); defer { f.cleanup() }
        let first = try await f.seed(remote: true), changes = try await f.library.pendingSyncChanges()
        await #expect(throws: ProfileLibraryError.revisionConflict) {
            try await f.library.updateSubscription(first.id, expectedRevisionID: UUID(), allowUnpreparedResources: true)
        }
        #expect(await f.fetcher.etags == [nil])
        await f.fetcher.enqueue(DownloadedSubscription(content: nil, etag: "same-etag", usage: SubscriptionUsage.parse("download=12")))
        let same = try await f.library.updateSubscription(first.id, expectedRevisionID: first.revisionID, allowUnpreparedResources: true)
        #expect(same.revisionID == first.revisionID && same.usage?.downloaded == 12)
        #expect(await f.validator.offlineCalls == 0)
        #expect(try await f.library.pendingSyncChanges() == changes)
        await f.fetcher.enqueue(DownloadedSubscription(content: nil))
        await #expect(throws: ProfileLibraryError.invalidContent) { try await f.library.updateSubscription(first.id, force: true, allowUnpreparedResources: true) }
        #expect(try await f.library.records() == [same])
    }

    @Test func cancelledUncooperativeDownloadCannotReachValidationOrPublish() async throws {
        let f = try UpdateFixture(); defer { f.cleanup() }
        let first = try await f.seed(remote: true), changes = try await f.library.pendingSyncChanges()
        await f.fetcher.enqueue(DownloadedSubscription(content: next))
        await f.fetcher.holdNext()
        let task = Task { try await f.library.updateSubscription(first.id, allowUnpreparedResources: true) }
        await f.fetcher.waitUntilHeld(); task.cancel(); await f.fetcher.release()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(await f.validator.offlineCalls == 0)
        try await f.assertUnchanged(first, changes: changes)
    }
}
