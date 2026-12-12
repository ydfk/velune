import Foundation
import Testing
@testable import VeluneConfiguration

private actor IssueContextValidator: ProfileValidating {
    private var hold = false
    private var held: CheckedContinuation<Void, Never>?
    private var waiter: CheckedContinuation<Void, Never>?
    func arm() { hold = true }
    func wait() async { if held != nil { return }; await withCheckedContinuation { waiter = $0 } }
    func release() { held?.resume(); held = nil }
    func validate(_ content: Data) async throws {
        if content.starts(with: IssueContextTests.valid) { return }
        if hold { hold = false; await withCheckedContinuation { held = $0; waiter?.resume(); waiter = nil } }
        let fields: [String: Any] = ["schemaVersion": 1, "sourceSHA256": SnapshotReader.digest(content),
            "code": "missingReference", "section": "rules", "index": 0,
            "position": ["line": 2, "column": 3, "kind": "entry"]]
        throw try ConfigurationIssue.decode(JSONSerialization.data(withJSONObject: fields), source: content)
    }
}
private actor IssueContextFetcher: SubscriptionFetching {
    private var first = true
    func fetch(_ url: URL, etag: String?) -> DownloadedSubscription {
        defer { first = false }
        return DownloadedSubscription(content: first ? IssueContextTests.valid : IssueContextTests.invalid, etag: "synthetic")
    }
}
private final class IssueContextSecrets: ProfileSecretStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var sources: [UUID: URL] = [:]
    func saveSource(_ url: URL, for id: UUID) { lock.withLock { sources[id] = url } }
    func source(for id: UUID) throws -> URL {
        try lock.withLock { guard let url = sources[id] else { throw ProfileLibraryError.credentialsUnavailable }; return url }
    }
    func removeSource(for id: UUID) { lock.withLock { sources[id] = nil } }
}
@MainActor struct IssueContextTests {
    nonisolated static let valid = Data("rules:\n - MATCH,DIRECT\n".utf8)
    nonisolated static let invalid = Data("rules:\n - MATCH,Missing-private\n".utf8)
    @Test func rejectedDownloadedCandidateNeverLocatesTheRetainedSource() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = try ProfileLibrary(root: root, secrets: IssueContextSecrets(), fetcher: IssueContextFetcher(), validator: IssueContextValidator())
        let record = try await library.addSubscription(name: "Remote", url: URL(string: "https://example.invalid/synthetic")!)
        let changes = try await library.pendingSyncChanges()
        do {
            _ = try await library.updateSubscription(record.id)
            Issue.record("错误下载候选被保存")
        } catch let issue as ConfigurationIssue {
            #expect(issue.scope == .downloaded && issue.matches(Self.invalid))
            #expect(issue.sourceRange(in: String(decoding: Self.invalid, as: UTF8.self)) == nil)
            #expect(issue.errorDescription?.hasPrefix("下载的新原文") == true)
        }
        let editor = ProfileRevisionController(library: library)
        await editor.bind(record)
        #expect(!(await editor.submit()))
        #expect(editor.validationIssue == nil && editor.failure?.hasPrefix("下载的新原文") == true)
        #expect(try await library.content(for: record.id) == Self.valid)
        #expect(try await library.records() == [record])
        #expect(try await library.pendingSyncChanges() == changes)
    }
    @Test func localIssueLocatesOnlySubmittedDraftAndEditingInvalidatesIt() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = try ProfileLibrary(root: root, secrets: IssueContextSecrets(), fetcher: IssueContextFetcher(), validator: IssueContextValidator())
        let record = try await library.importLocal(name: "Local", content: Self.valid)
        let editor = ProfileRevisionController(library: library)
        await editor.bind(record); editor.draft = String(decoding: Self.invalid, as: UTF8.self)
        #expect(!(await editor.submit()))
        let issue = try #require(editor.validationIssue), range = try #require(issue.sourceRange(in: editor.draft))
        #expect(String(editor.draft[range]) == " - MATCH,Missing-private")
        #expect(try await library.content(for: record.id) == Self.valid)
        editor.draft = String(decoding: Self.valid, as: UTF8.self) + "# corrected\n"
        #expect(editor.validationIssue == nil)
        #expect(await editor.submit())
        #expect(editor.failure == nil)
    }

    @Test func cancellationWinsOverLateCandidateDiagnosticAfterDrain() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let validator = IssueContextValidator()
        let library = try ProfileLibrary(root: root, secrets: IssueContextSecrets(), fetcher: IssueContextFetcher(), validator: validator)
        let record = try await library.importLocal(name: "Local", content: Self.valid)
        let editor = ProfileRevisionController(library: library)
        await editor.bind(record); editor.draft = String(decoding: Self.invalid, as: UTF8.self)
        await validator.arm()
        let saving = Task { await editor.submit() }
        await validator.wait(); editor.cancel()
        #expect(editor.busy)
        await validator.release()
        #expect(!(await saving.value))
        #expect(editor.validationIssue == nil && editor.needsRecheck && editor.failure?.contains("操作已取消") == true)
        #expect(try await library.content(for: record.id) == Self.valid)
    }


    @Test func canonicalUnicodeChangesInvalidateIssueAndRemainDirtyByExactBytes() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = try ProfileLibrary(root: root, secrets: IssueContextSecrets(), fetcher: IssueContextFetcher(), validator: IssueContextValidator())
        let record = try await library.importLocal(name: "Local", content: Self.valid)
        let editor = ProfileRevisionController(library: library)
        await editor.bind(record); editor.draft = "rules:\n - MATCH,é\n"
        #expect(!(await editor.submit()))
        #expect(editor.validationIssue != nil)
        editor.draft = editor.draft.decomposedStringWithCanonicalMapping
        #expect(editor.validationIssue == nil)
        #expect(await editor.reload(record))
        editor.draft += "# café\n"
        #expect(await editor.submit())
        let before = try #require(editor.record?.revisionID)
        editor.draft = editor.draft.decomposedStringWithCanonicalMapping
        #expect(editor.dirty)
        #expect(await editor.submit())
        #expect(editor.record?.revisionID != before)
        #expect(try await library.content(for: record.id) == Data(editor.draft.utf8))
    }

}
