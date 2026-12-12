import Foundation
import Testing
@testable import VeluneConfiguration

private actor RevisionValidator: ProfileValidating, BackupProfileValidating {
    private var hold = false
    private var held: CheckedContinuation<Void, Never>?
    private var waiter: CheckedContinuation<Void, Never>?
    func arm() { hold = true }
    func wait() async { if held != nil { return }; await withCheckedContinuation { waiter = $0 } }
    func release() { held?.resume(); held = nil }
    func validate(_ content: Data) throws {
        guard content == Data("seed".utf8) else { throw ProfileResourceFailure.missingAttachment }
    }
    func validateForBackupRestore(_ content: Data) async throws -> BackupValidationResult {
        if hold { hold = false; await withCheckedContinuation { held = $0; waiter?.resume(); waiter = nil } }
        guard content != Data("invalid".utf8) else { throw ProfileLibraryError.invalidContent }
        return .needsResources
    }
}
private actor RevisionFetcher: SubscriptionFetching {
    var replies: [DownloadedSubscription] = []
    func enqueue(_ value: DownloadedSubscription) { replies.append(value) }
    func fetch(_ url: URL, etag: String?) throws -> DownloadedSubscription {
        guard !replies.isEmpty else { throw SubscriptionDownloadError.transport }
        return replies.removeFirst()
    }
}
private final class RevisionSecrets: ProfileSecretStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var urls: [UUID: URL] = [:]
    func saveSource(_ url: URL, for id: UUID) { lock.withLock { urls[id] = url } }
    func source(for id: UUID) throws -> URL {
        try lock.withLock { guard let url = urls[id] else { throw ProfileLibraryError.credentialsUnavailable }; return url }
    }
    func removeSource(for id: UUID) { lock.withLock { urls[id] = nil } }
}
private struct RevisionFixture {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let validator = RevisionValidator(), fetcher = RevisionFetcher()
    let library: ProfileLibrary
    init() throws { library = try ProfileLibrary(root: root, secrets: RevisionSecrets(), fetcher: fetcher, validator: validator) }
    func cleanup() { try? FileManager.default.removeItem(at: root) }
    func seed(remote: Bool = false) async throws -> ProfileRecord {
        if remote {
            await fetcher.enqueue(DownloadedSubscription(content: Data("seed".utf8), etag: "seed"))
            return try await library.addSubscription(name: "Remote", url: URL(string: "https://example.invalid/synthetic")!)
        }
        return try await library.importLocal(name: "Local", content: Data("seed".utf8))
    }
}
@MainActor struct ProfileRevisionControllerTests {
    @Test func strictFailurePreservesDraftAndExplicitSaveAdoptsVerifiedNewSource() async throws {
        let f = try RevisionFixture(); defer { f.cleanup() }
        let record = try await f.seed(), editor = ProfileRevisionController(library: f.library)
        await editor.bind(record)
        #expect(editor.loaded && !editor.allowUnpreparedResources && !editor.canSubmit)
        editor.draft = "pending"
        #expect(!(await editor.submit()))
        #expect(editor.draft == "pending" && editor.dirty && editor.failure != nil && editor.record == record)
        editor.allowUnpreparedResources = true
        #expect(await editor.submit())
        #expect(!editor.dirty && editor.record?.revisionID != record.revisionID && editor.notice?.contains("补齐") == true)
        #expect(try await f.library.revisionDocument(for: record.id).content == Data("pending".utf8))
    }
    @Test func unmodifiedSubscriptionReportsPreparationUnchangedAndFailureKeepsLastSource() async throws {
        let f = try RevisionFixture(); defer { f.cleanup() }
        let record = try await f.seed(remote: true), editor = ProfileRevisionController(library: f.library)
        await editor.bind(record)
        await f.fetcher.enqueue(DownloadedSubscription(content: nil, etag: "seed"))
        #expect(await editor.submit())
        #expect(editor.record?.revisionID == record.revisionID && editor.notice?.contains("资源准备状态未改变") == true)
        await f.fetcher.enqueue(DownloadedSubscription(content: Data("pending".utf8)))
        #expect(!(await editor.submit()))
        #expect(editor.draft == "seed" && editor.record?.revisionID == record.revisionID && editor.notice == nil)
        editor.allowUnpreparedResources = true
        await f.fetcher.enqueue(DownloadedSubscription(content: Data("pending".utf8)))
        #expect(await editor.submit())
        #expect(editor.draft == "pending" && editor.record?.source == .subscription)
    }
    @Test func cancelKeepsBusyUntilActualValidationDrainsAndRequiresExplicitReread() async throws {
        let f = try RevisionFixture(); defer { f.cleanup() }
        let record = try await f.seed(), editor = ProfileRevisionController(library: f.library)
        await editor.bind(record); editor.draft = "pending"; editor.allowUnpreparedResources = true
        await f.validator.arm()
        let saving = Task { await editor.submit() }
        await f.validator.wait(); editor.cancel()
        #expect(editor.busy && editor.cancelling && !editor.canSubmit)
        await f.validator.release()
        #expect(!(await saving.value))
        #expect(!editor.busy && editor.needsRecheck && editor.draft == "pending")
        #expect(try await f.library.content(for: record.id) == Data("seed".utf8))
        #expect(await editor.reload(record))
        #expect(!editor.needsRecheck && editor.draft == "seed")
    }
    @Test func closeAndNewReadDrainOldWorkAndRejectLatePublication() async throws {
        let f = try RevisionFixture(); defer { f.cleanup() }
        let record = try await f.seed(), editor = ProfileRevisionController(library: f.library)
        await editor.bind(record); editor.draft = "pending"; editor.allowUnpreparedResources = true
        await f.validator.arm()
        let saving = Task { await editor.submit() }
        await f.validator.wait(); editor.close()
        let reread = Task { await editor.reload(record) }
        await Task.yield()
        #expect(editor.busy && editor.draft == "pending")
        await f.validator.release()
        #expect(!(await saving.value))
        #expect(await reread.value)
        #expect(editor.draft == "seed" && !editor.dirty && !editor.needsRecheck && editor.notice == nil)
    }
    @Test func externalRevisionPreservesDraftUntilExplicitLatestRead() async throws {
        let f = try RevisionFixture(); defer { f.cleanup() }
        let record = try await f.seed(), editor = ProfileRevisionController(library: f.library)
        await editor.bind(record); editor.draft = "unsaved"
        let remote = try await f.library.editLocal(record.id, content: Data("newer".utf8), allowUnpreparedResources: true)
        await editor.bind(remote)
        #expect(editor.stale && editor.draft == "unsaved" && !editor.canSubmit)
        // 明确重读可采纳实际最新版本，即使宿主记录仍是较早版本。
        #expect(await editor.reload(record))
        #expect(editor.record?.revisionID == remote.revisionID && editor.draft == "newer" && !editor.stale)
    }
    @Test func sourceChangeDuringSaveAndDeletionCannotRestoreStaleEditorState() async throws {
        let f = try RevisionFixture(); defer { f.cleanup() }
        let record = try await f.seed(), editor = ProfileRevisionController(library: f.library)
        await editor.bind(record); editor.draft = "unsaved"; editor.allowUnpreparedResources = true
        await f.validator.arm()
        let saving = Task { await editor.submit() }
        await f.validator.wait()
        let latest = try await f.library.editLocal(record.id, content: Data("newer".utf8), allowUnpreparedResources: true)
        await editor.bind(latest); await f.validator.release()
        #expect(!(await saving.value))
        #expect(editor.stale && editor.draft == "unsaved" && editor.notice == nil)
        _ = try await f.library.remove(record.id)
        editor.invalidateSource(removed: true)
        #expect(!(await editor.reload(latest)))
        #expect(editor.stale && editor.draft == "unsaved")
    }
}
