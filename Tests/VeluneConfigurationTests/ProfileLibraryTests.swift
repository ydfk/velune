import Foundation
import Testing
@testable import VeluneConfiguration

private struct FixtureValidator: ProfileValidating {
    func validate(_ content: Data) async throws {
        if content.starts(with: Data("invalid".utf8)) { throw ProfileLibraryError.invalidContent }
    }
}

private final class FixtureSecrets: ProfileSecretStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [UUID: URL] = [:]
    private var rejectSave = false
    private var rejectRemoval = false
    func failingSave(_ value: Bool) { lock.withLock { rejectSave = value } }
    func failingRemoval(_ value: Bool) { lock.withLock { rejectRemoval = value } }
    func saveSource(_ url: URL, for id: UUID) throws {
        try lock.withLock {
            if rejectSave { throw ProfileLibraryError.credentialsUnavailable }
            values[id] = url
        }
    }
    func source(for id: UUID) throws -> URL {
        try lock.withLock {
            guard let value = values[id] else { throw ProfileLibraryError.credentialsUnavailable }
            return value
        }
    }
    func removeSource(for id: UUID) throws {
        try lock.withLock {
            if rejectRemoval { throw ProfileLibraryError.credentialsUnavailable }
            values[id] = nil
        }
    }
}

private actor FixtureFetcher: SubscriptionFetching {
    enum Reply: Sendable { case response(DownloadedSubscription), failure }
    private var replies: [Reply]
    private var observedETags: [String?] = []
    init(_ replies: [Reply]) { self.replies = replies }
    func fetch(_ url: URL, etag: String?) async throws -> DownloadedSubscription {
        observedETags.append(etag)
        guard !replies.isEmpty else { throw SubscriptionDownloadError.transport }
        switch replies.removeFirst() {
        case .response(let response): return response
        case .failure: throw SubscriptionDownloadError.transport
        }
    }
    func requestedETags() -> [String?] { observedETags }
}

private actor ControlledFetcher: SubscriptionFetching {
    private var initial: Data?
    private var pending: [CheckedContinuation<DownloadedSubscription, any Error>?] = []
    init(initial: Data) { self.initial = initial }
    func fetch(_ url: URL, etag: String?) async throws -> DownloadedSubscription {
        if let first = initial {
            initial = nil
            return DownloadedSubscription(content: first, etag: "seed")
        }
        return try await withCheckedThrowingContinuation { pending.append($0) }
    }
    func waitForRequests(_ count: Int) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while pending.count < count {
            guard ContinuousClock.now < deadline else { throw SubscriptionDownloadError.transport }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
    func answer(_ index: Int, with content: Data) {
        pending[index]?.resume(returning: DownloadedSubscription(content: content))
        pending[index] = nil
    }
    func answerNotModified(_ index: Int) {
        pending[index]?.resume(returning: DownloadedSubscription(content: nil, etag: "seed"))
        pending[index] = nil
    }
}

struct ProfileLibraryTests {
    private let original = Data("rules: [MATCH,DIRECT]".utf8)
    private let source = URL(string: "https://fixture.invalid/subscribe?token=private-source-marker")!

    private func withRoot(_ body: (URL) async throws -> Void) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try await body(root)
    }

    @Test func localProfilesPersistReorderSelectAndDuplicate() async throws {
        try await withRoot { root in
            let secrets = FixtureSecrets(), fetcher = FixtureFetcher([])
            let library = try ProfileLibrary(root: root, secrets: secrets, fetcher: fetcher, validator: FixtureValidator())
            let first = try await library.importLocal(name: " First ", content: original)
            let copy = try await library.duplicateAsLocal(first.id, name: "Second")
            try await library.rename(first.id, to: "Renamed")
            try await library.reorder([copy.id, first.id])
            try await library.select(first.id)
            #expect(try await library.records().map(\.name) == ["Second", "Renamed"])
            let reopened = try ProfileLibrary(root: root, secrets: secrets, fetcher: fetcher, validator: FixtureValidator())
            #expect(try await reopened.selectedProfileID() == first.id)
            #expect(try await reopened.content(for: copy.id) == original)
            #expect(first.revisionID != copy.revisionID)
        }
    }


    @Test func subscriptionCopyHasIndependentIdentitySecretsMetadataAndLaterEdits() async throws {
        try await withRoot { root in
            let firstSource = Data("mode: rule\nrules: ['MATCH,DIRECT']\n".utf8)
            let nextSource = firstSource + Data("# remote changed\n".utf8)
            let usage = SubscriptionUsage.parse("upload=3; download=5; total=100")
            let secrets = FixtureSecrets()
            let fetcher = FixtureFetcher([
                .response(DownloadedSubscription(content: firstSource, etag: "original", usage: usage)),
                .response(DownloadedSubscription(content: nextSource, etag: "next", usage: usage))
            ])
            let library = try ProfileLibrary(root: root, secrets: secrets, fetcher: fetcher, validator: FixtureValidator())
            let remote = try await library.addSubscription(name: "Remote", url: source)
            try await library.select(remote.id)
            let beforeChanges = try await library.pendingSyncChanges()
            let copy = try await library.duplicateAsLocal(remote.id, name: "Independent")
            #expect(copy.id != remote.id && copy.revisionID != remote.revisionID)
            #expect(copy.source == .local && copy.usage == nil)
            #expect(try await library.content(for: copy.id) == firstSource)
            #expect(try await library.selectedProfileID() == remote.id)
            #expect(try await library.records().first(where: { $0.id == remote.id }) == remote)
            #expect(try secrets.source(for: remote.id) == source)
            #expect(throws: ProfileLibraryError.credentialsUnavailable) { try secrets.source(for: copy.id) }
            let remoteChange = try #require(beforeChanges.first(where: { $0.profileID == remote.id }))
            #expect(try await library.pendingSyncChanges().contains(remoteChange))
            let localSource = firstSource + Data("# local copy changed\n".utf8)
            let edited = try await library.editLocal(copy.id, content: localSource)
            let updated = try await library.updateSubscription(remote.id)
            #expect(updated.usage == usage)
            #expect(try await library.content(for: remote.id) == nextSource)
            #expect(try await library.content(for: copy.id) == localSource)
            #expect(await fetcher.requestedETags() == [nil, "original"])
            let reopened = try ProfileLibrary(root: root, secrets: secrets, fetcher: fetcher, validator: FixtureValidator())
            #expect(try await reopened.selectedProfileID() == remote.id)
            #expect(try await reopened.records().first(where: { $0.id == copy.id }) == edited)
            #expect(try await reopened.content(for: copy.id) == localSource)
            _ = try await reopened.remove(copy.id)
            #expect(try secrets.source(for: remote.id) == source)
            #expect(try await reopened.content(for: remote.id) == nextSource)
        }
    }

    @Test func invalidImportAndFailedCredentialWriteLeaveNoProfile() async throws {
        try await withRoot { root in
            let secrets = FixtureSecrets()
            let fetcher = FixtureFetcher([.response(DownloadedSubscription(content: original))])
            let library = try ProfileLibrary(root: root, secrets: secrets, fetcher: fetcher, validator: FixtureValidator())
            await #expect(throws: ProfileLibraryError.invalidContent) {
                try await library.importLocal(name: "Invalid", content: Data("invalid".utf8))
            }
            secrets.failingSave(true)
            await #expect(throws: ProfileLibraryError.credentialsUnavailable) {
                try await library.addSubscription(name: "Remote", url: source)
            }
            #expect(try await library.records().isEmpty)
            let files = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)!
            #expect(files.compactMap { $0 as? URL }.filter { $0.pathExtension == "yaml" }.isEmpty)
        }
    }

    @Test func failedUpdatesPreserveExistingRevisionAndContent() async throws {
        try await withRoot { root in
            let secrets = FixtureSecrets()
            let fetcher = FixtureFetcher([
                .response(DownloadedSubscription(content: original, etag: "first")), .failure,
                .response(DownloadedSubscription(content: Data("invalid".utf8)))
            ])
            let library = try ProfileLibrary(root: root, secrets: secrets, fetcher: fetcher, validator: FixtureValidator())
            let first = try await library.addSubscription(name: "Remote", url: source)
            await #expect(throws: SubscriptionDownloadError.transport) { try await library.updateSubscription(first.id) }
            await #expect(throws: ProfileLibraryError.invalidContent) { try await library.updateSubscription(first.id) }
            #expect(try await library.records().first?.revisionID == first.revisionID)
            #expect(try await library.content(for: first.id) == original)
            #expect(try secrets.source(for: first.id) == source)
        }
    }

    @Test func notModifiedResponsePreservesRevisionAndAcceptsUsage() async throws {
        try await withRoot { root in
            let usage = SubscriptionUsage.parse("upload=3; download=5; total=100; expire=1800000000")
            let fetcher = FixtureFetcher([
                .response(DownloadedSubscription(content: original, etag: "v1")),
                .response(DownloadedSubscription(content: nil, etag: "v1", usage: usage))
            ])
            let library = try ProfileLibrary(root: root, secrets: FixtureSecrets(), fetcher: fetcher, validator: FixtureValidator())
            let first = try await library.addSubscription(name: "Remote", url: source)
            let updated = try await library.updateSubscription(first.id)
            #expect(updated.revisionID == first.revisionID)
            #expect(updated.usage?.used == 8)
            await #expect(throws: ProfileLibraryError.remoteReadOnly) { try await library.editLocal(first.id, content: original) }
        }
    }

    @Test func staleNetworkResponseCannotOverwriteNewerRevision() async throws {
        try await withRoot { root in
            let fetcher = ControlledFetcher(initial: original)
            let library = try ProfileLibrary(root: root, secrets: FixtureSecrets(), fetcher: fetcher, validator: FixtureValidator())
            let first = try await library.addSubscription(name: "Remote", url: source)
            let stale = Task { try await library.updateSubscription(first.id) }
            try await fetcher.waitForRequests(1)
            let newest = Task { try await library.updateSubscription(first.id) }
            try await fetcher.waitForRequests(2)
            let content = Data("newest".utf8)
            await fetcher.answer(1, with: content)
            _ = try await newest.value
            await fetcher.answer(0, with: Data("stale".utf8))
            await #expect(throws: ProfileLibraryError.revisionConflict) { try await stale.value }
            #expect(try await library.content(for: first.id) == content)
        }
    }

    @Test func deletionDuringDownloadCannotReviveProfile() async throws {
        try await withRoot { root in
            let fetcher = ControlledFetcher(initial: original)
            let library = try ProfileLibrary(root: root, secrets: FixtureSecrets(), fetcher: fetcher, validator: FixtureValidator())
            let first = try await library.addSubscription(name: "Remote", url: source)
            let updating = Task { try await library.updateSubscription(first.id) }
            try await fetcher.waitForRequests(1)
            #expect(try await library.remove(first.id))
            await fetcher.answer(0, with: original)
            await #expect(throws: ProfileLibraryError.notFound) { try await updating.value }
            #expect(try await library.records().isEmpty)
        }
    }

    @Test func deletionCleanupRetriesAfterStoreReload() async throws {
        try await withRoot { root in
            let secrets = FixtureSecrets()
            let fetcher = FixtureFetcher([.response(DownloadedSubscription(content: original))])
            let library = try ProfileLibrary(root: root, secrets: secrets, fetcher: fetcher, validator: FixtureValidator())
            let first = try await library.addSubscription(name: "Remote", url: source)
            try await library.select(first.id)
            secrets.failingRemoval(true)
            #expect(try await !library.remove(first.id))
            #expect(try await library.records().isEmpty)
            #expect(try await library.selectedProfileID() == nil)
            let reopened = try ProfileLibrary(root: root, secrets: secrets, fetcher: fetcher, validator: FixtureValidator())
            secrets.failingRemoval(false)
            #expect(try await reopened.retryRemovalCleanup())
            #expect(throws: ProfileLibraryError.credentialsUnavailable) { try secrets.source(for: first.id) }
        }
    }

    @Test func subscriptionAddressIsAbsentFromOrdinaryLibraryFiles() async throws {
        try await withRoot { root in
            let library = try ProfileLibrary(
                root: root, secrets: FixtureSecrets(),
                fetcher: FixtureFetcher([.response(DownloadedSubscription(content: original))]), validator: FixtureValidator()
            )
            _ = try await library.addSubscription(name: "Remote", url: source)
            let marker = Data("private-source-marker".utf8)
            let files = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey])!
            for file in files.allObjects.compactMap({ $0 as? URL }) {
                if try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true {
                    #expect(try Data(contentsOf: file).range(of: marker) == nil)
                }
            }
        }
    }
}

extension ProfileLibraryTests {
    @Test func importsBoundedLocalFileAndRepairsCorruptedSubscriptionCache() async throws {
        try await withRoot { root in
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let yaml = root.appendingPathComponent("Local.yaml")
            try original.write(to: yaml)
            let repaired = Data("repaired".utf8)
            let fetcher = FixtureFetcher([
                .response(DownloadedSubscription(content: original, etag: "v1")),
                .response(DownloadedSubscription(content: repaired, etag: "v2"))
            ])
            let library = try ProfileLibrary(root: root, secrets: FixtureSecrets(), fetcher: fetcher, validator: FixtureValidator())
            let local = try await library.importFile(yaml)
            #expect(local.name == "Local")
            let remote = try await library.addSubscription(name: "Remote", url: source)
            let cached = root.appendingPathComponent("profile-content")
                .appendingPathComponent(remote.id.uuidString).appendingPathComponent(remote.revisionID.uuidString + ".yaml")
            try Data("damaged".utf8).write(to: cached)
            let updated = try await library.updateSubscription(remote.id)
            #expect(updated.revisionID != remote.revisionID)
            #expect(try await library.content(for: remote.id) == repaired)
            #expect(await fetcher.requestedETags() == [nil, nil])
        }
    }
}

extension ProfileLibraryTests {
    @Test func cancelledConditionalUpdateDoesNotCommitMetadata() async throws {
        try await withRoot { root in
            let fetcher = ControlledFetcher(initial: original)
            let library = try ProfileLibrary(root: root, secrets: FixtureSecrets(), fetcher: fetcher, validator: FixtureValidator())
            let first = try await library.addSubscription(name: "Remote", url: source)
            let before = try await library.records().first
            let updating = Task { try await library.updateSubscription(first.id) }
            try await fetcher.waitForRequests(1)
            updating.cancel()
            await fetcher.answerNotModified(0)
            await #expect(throws: CancellationError.self) { try await updating.value }
            #expect(try await library.records().first == before)
        }
    }
}

extension ProfileLibraryTests {
    @Test func staleEditorRevisionCannotOverwriteNewerContent() async throws {
        try await withRoot { root in
            let library = try ProfileLibrary(root: root, secrets: FixtureSecrets(), fetcher: FixtureFetcher([]), validator: FixtureValidator())
            let first = try await library.importLocal(name: "Local", content: original)
            let updated = try await library.editLocal(first.id, content: Data("new version".utf8), expectedRevisionID: first.revisionID)
            await #expect(throws: ProfileLibraryError.revisionConflict) {
                try await library.editLocal(first.id, content: Data("stale editor".utf8), expectedRevisionID: first.revisionID)
            }
            #expect(try await library.content(for: first.id) == Data("new version".utf8))
            #expect(try await library.records().first?.revisionID == updated.revisionID)
        }
    }
}
