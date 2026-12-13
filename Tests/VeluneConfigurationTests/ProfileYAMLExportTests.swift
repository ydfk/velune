import Foundation
import Testing
@testable import VeluneConfiguration

private struct ExportValidator: ProfileValidating {
    func validate(_ content: Data) async throws {}
}
private actor ExportFetcher: SubscriptionFetching {
    let content: Data
    private(set) var calls = 0
    init(_ content: Data) { self.content = content }
    func fetch(_ url: URL, etag: String?) async throws -> DownloadedSubscription {
        calls += 1; return DownloadedSubscription(content: content)
    }
}
private final class ExportSecrets: ProfileSecretStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var sources: [UUID: URL] = [:]
    private var reads = 0
    var readCount: Int { lock.withLock { reads } }
    func saveSource(_ url: URL, for id: UUID) { lock.withLock { sources[id] = url } }
    func source(for id: UUID) throws -> URL {
        try lock.withLock { reads += 1; guard let source = sources[id] else { throw ProfileLibraryError.credentialsUnavailable }; return source }
    }
    func removeSource(for id: UUID) { lock.withLock { sources[id] = nil } }
}
private func exportRecord(id: UUID = UUID(), revision: UUID = UUID(), name: String = "原文", source: ProfileSourceKind = .local) -> ProfileRecord {
    ProfileRecord(id: id, name: name, source: source, revisionID: revision, updatedAt: Date(), order: 0, usage: nil)
}
struct ProfileYAMLExportTests {
    @Test func exportPreservesExactRawBytesAndHasNoLibraryOrCredentialSideEffects() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let raw = Data("\u{feff}# e\u{301} 保留注释\r\nmixed-port: 7890\r\nrules: ['MATCH,DIRECT']\r\n".utf8)
        let secrets = ExportSecrets(), fetcher = ExportFetcher(raw)
        let library = try ProfileLibrary(root: root, secrets: secrets, fetcher: fetcher, validator: ExportValidator())
        let source = URL(string: "https://example.invalid/subscribe?token=synthetic-private-source")!
        let profile = try await library.addSubscription(name: "旅行.yaml", url: source)
        try await library.select(profile.id)
        let changes = try await library.pendingSyncChanges(), records = try await library.records()
        let reads = secrets.readCount
        let exported = try await library.yamlExport(profileID: profile.id, expectedRevisionID: profile.revisionID, expectedSource: .subscription)
        #expect(exported.content == raw && exported.digest == SnapshotReader.digest(raw))
        #expect(exported.filename == "Velune-旅行.yaml")
        #expect(!String(decoding: exported.content, as: UTF8.self).contains("synthetic-private-source"))
        #expect(exported.profileID == profile.id && exported.revisionID == profile.revisionID && exported.source == .subscription)
        #expect(try await library.records() == records)
        #expect(try await library.selectedProfileID() == profile.id)
        #expect(try await library.pendingSyncChanges() == changes)
        #expect(await fetcher.calls == 1 && secrets.readCount == reads)
    }
    @Test func oldRevisionWrongSourceAndRemovedProfileCannotBecomeNewExport() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let first = Data("rules: ['MATCH,DIRECT']".utf8), next = Data("rules: ['MATCH,REJECT']".utf8)
        let library = try ProfileLibrary(root: root, secrets: ExportSecrets(), fetcher: ExportFetcher(first), validator: ExportValidator())
        let profile = try await library.importLocal(name: "本地", content: first)
        let frozen = try await library.yamlExport(profileID: profile.id, expectedRevisionID: profile.revisionID, expectedSource: .local)
        await #expect(throws: ProfileLibraryError.revisionConflict) {
            try await library.yamlExport(profileID: profile.id, expectedRevisionID: profile.revisionID, expectedSource: .subscription)
        }
        let edited = try await library.editLocal(profile.id, content: next)
        await #expect(throws: ProfileLibraryError.revisionConflict) {
            try await library.yamlExport(profileID: profile.id, expectedRevisionID: profile.revisionID, expectedSource: .local)
        }
        #expect(try await library.yamlExport(profileID: edited.id, expectedRevisionID: edited.revisionID, expectedSource: .local).content == next)
        #expect(frozen.content == first)
        _ = try await library.remove(profile.id)
        await #expect(throws: ProfileLibraryError.notFound) {
            try await library.yamlExport(profileID: edited.id, expectedRevisionID: edited.revisionID, expectedSource: .local)
        }
    }
    @Test func exportPreservesSavedUTF16BytesWithoutTranscoding() throws {
        let text = "# 原文\r\nrules: ['MATCH,DIRECT']\r\n"
        for encoding in [String.Encoding.utf16LittleEndian, .utf16BigEndian] {
            let bom = encoding == .utf16LittleEndian ? Data([0xff, 0xfe]) : Data([0xfe, 0xff])
            let raw = bom + (try #require(text.data(using: encoding)))
            let value = try ProfileYAMLExport(document: ProfileRevisionDocument(record: exportRecord(), content: raw))
            #expect(value.content == raw && value.digest == SnapshotReader.digest(raw))
        }
    }
    @Test func fileNamesCannotCarryPathsControlsBidiOrUnboundedUnicode() throws {
        for name in ["../../private/file", "C:\\secret:\r\n\0x", "\u{202e}hidden\u{2066}", "...", "X.YAML",
                     String(repeating: "界👩🏽‍💻", count: 1000), "e" + String(repeating: "\u{301}", count: 10000)] {
            let value = try ProfileYAMLExport(document: ProfileRevisionDocument(record: exportRecord(name: name), content: Data([65])))
            #expect(value.filename.hasPrefix("Velune-") && value.filename.hasSuffix(".yaml"))
            #expect(value.filename.utf8.count <= 132)
            #expect(!value.filename.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) || $0.properties.generalCategory == .format })
            #expect(!value.filename.contains("/") && !value.filename.contains("\\") && !value.filename.contains(":"))
        }
    }
    @Test func exportRejectsEmptyAndOversizedContent() {
        for content in [Data(), Data(repeating: 65, count: SnapshotReader.maximumSize + 1)] {
            #expect(throws: ProfileLibraryError.invalidContent) {
                try ProfileYAMLExport(document: ProfileRevisionDocument(record: exportRecord(), content: content))
            }
        }
    }
}

@MainActor private final class HeldExportProvider: ProfileYAMLExportProviding {
    let initial: ProfileYAMLExport
    var reply: ProfileYAMLExport?
    var error: (any Error)?
    var hold = false
    private var continuation: CheckedContinuation<ProfileYAMLExport, any Error>?
    private var waiter: CheckedContinuation<Void, Never>?
    init(_ initial: ProfileYAMLExport) { self.initial = initial }
    func yamlExport(profileID: UUID, expectedRevisionID: UUID, expectedSource: ProfileSourceKind) async throws -> ProfileYAMLExport {
        if hold { hold = false; return try await withCheckedThrowingContinuation { continuation = $0; waiter?.resume(); waiter = nil } }
        if let error { throw error }
        return reply ?? initial
    }
    func wait() async { if continuation != nil { return }; await withCheckedContinuation { waiter = $0 } }
    func answer(_ value: ProfileYAMLExport) { continuation?.resume(returning: value); continuation = nil }
}
@MainActor struct ProfileExportControllerTests {
    @Test func closeClearsPayloadAndIgnoresLateRead() async throws {
        let record = exportRecord(), payload = try ProfileYAMLExport(document: ProfileRevisionDocument(record: record, content: Data([65])))
        let provider = HeldExportProvider(payload), controller = ProfileExportController(provider: provider)
        await controller.bind(record)
        #expect(controller.snapshot == payload)
        provider.hold = true; let read = Task { await controller.reload() }; await provider.wait()
        controller.close()
        #expect(controller.snapshot == nil && controller.readAt == nil && !controller.loading)
        provider.answer(payload); await read.value
        #expect(controller.snapshot == nil && controller.readAt == nil)
    }
    @Test func newIdentityRejectsOldReplyAndFailureCannotLeaveShareablePayload() async throws {
        let first = exportRecord(), next = exportRecord()
        let payload = try ProfileYAMLExport(document: ProfileRevisionDocument(record: first, content: Data([65])))
        let newer = try ProfileYAMLExport(document: ProfileRevisionDocument(record: next, content: Data([66])))
        let provider = HeldExportProvider(payload), controller = ProfileExportController(provider: provider)
        provider.hold = true; let firstRead = Task { await controller.bind(first) }; await provider.wait()
        provider.reply = newer; await controller.bind(next)
        provider.answer(payload); await firstRead.value
        #expect(controller.snapshot == newer)
        provider.error = NSError(domain: "synthetic-private-token", code: 1)
        await controller.reload()
        #expect(controller.snapshot == nil && controller.readAt == nil && controller.failure == .unavailable)
        #expect(controller.failure?.message.contains("synthetic-private-token") == false)
        provider.error = nil; provider.reply = payload; await controller.reload()
        #expect(controller.snapshot == nil && controller.failure == .sourceChanged)
        await controller.bind(nil)
        #expect(controller.snapshot == nil && controller.failure == .notFound)
    }
}
