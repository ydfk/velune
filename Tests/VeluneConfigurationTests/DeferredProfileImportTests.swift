import Foundation
import Testing
@testable import VeluneConfiguration

private actor DeferredImportValidator: ProfileValidating, BackupProfileValidating {
    var held = false
    private var continuation: CheckedContinuation<Void,Never>?
    private var waiter: CheckedContinuation<Void,Never>?
    func holdNext() { held = true }
    func waitUntilHeld() async { if continuation != nil { return }; await withCheckedContinuation { waiter = $0 } }
    func release() { continuation?.resume(); continuation = nil }
    func validate(_ content:Data) async throws { throw ProfileResourceFailure.missingAttachment }
    func validateForBackupRestore(_ content:Data) async throws -> BackupValidationResult {
        if held { held = false; await withCheckedContinuation { continuation = $0; waiter?.resume(); waiter = nil } }
        guard !content.starts(with:Data("invalid".utf8)) else { throw ProfileLibraryError.invalidContent }
        return .needsResources
    }
}
private struct StrictImportValidator: ProfileValidating { func validate(_ content:Data) async throws {} }
private struct DeferredImportFetcher: SubscriptionFetching {
    let content: Data
    func fetch(_ url:URL,etag:String?) async throws -> DownloadedSubscription { DownloadedSubscription(content:content) }
}
private final class DeferredImportSecrets: ProfileSecretStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [UUID:URL] = [:]
    func saveSource(_ url:URL,for id:UUID) { lock.withLock { values[id] = url } }
    func source(for id:UUID) throws -> URL { try lock.withLock { guard let value = values[id] else { throw ProfileLibraryError.credentialsUnavailable }; return value } }
    func removeSource(for id:UUID) { lock.withLock { values[id] = nil } }
}
struct DeferredProfileImportTests {
    private let content = Data("rule-providers: {local: {type: file, path: rules.yaml}}".utf8)
    private func root() -> URL { FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString) }
    private func library(root:URL,validator:any ProfileValidating) throws -> ProfileLibrary {
        try ProfileLibrary(root:root,secrets:DeferredImportSecrets(),fetcher:DeferredImportFetcher(content:content),validator:validator)
    }
    @Test func defaultImportStillRequiresResourcesAndExplicitDeferralPersistsOriginalOnly() async throws {
        let root = root(); defer { try? FileManager.default.removeItem(at:root) }
        let validator = DeferredImportValidator(), library = try library(root:root,validator:validator)
        await #expect(throws: ProfileResourceFailure.missingAttachment) { try await library.importLocal(name:"Strict",content:content) }
        #expect(try await library.records().isEmpty)
        let saved = try await library.importLocal(name:"Deferred",content:content,allowUnpreparedResources:true)
        #expect(try await library.content(for:saved.id) == content && saved.source == .local)
        #expect(try await library.selectedProfileID() == nil)
        let reopened = try self.library(root:root,validator:validator)
        #expect(try await reopened.content(for:saved.id) == content)
    }
    @Test func fileAndSubscriptionDeferralAreExplicitAndKeepSourceKinds() async throws {
        let root = root(); defer { try? FileManager.default.removeItem(at:root) }
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        let file = root.appendingPathComponent("chosen.yaml"); try content.write(to:file)
        let library = try library(root:root.appendingPathComponent("library"),validator:DeferredImportValidator())
        let local = try await library.importFile(file,allowUnpreparedResources:true)
        let remote = try await library.addSubscription(name:"Remote",url:URL(string:"https://example.invalid/synthetic")!,allowUnpreparedResources:true)
        #expect(local.source == .local && remote.source == .subscription && local.name == "chosen")
        #expect(try await library.content(for:local.id) == content)
        #expect(try await library.content(for:remote.id) == content)
    }
    @Test func cancelledDeferredValidationCannotAppendProfile() async throws {
        let root = root(); defer { try? FileManager.default.removeItem(at:root) }
        let validator = DeferredImportValidator(), library = try library(root:root,validator:validator)
        await validator.holdNext()
        let operation = Task { try await library.importLocal(name:"Cancelled",content:content,allowUnpreparedResources:true) }
        await validator.waitUntilHeld(); operation.cancel(); await validator.release()
        do { _ = try await operation.value; Issue.record("取消导入仍插入资料") } catch is CancellationError {}
        #expect(try await library.records().isEmpty)
        #expect(try await library.pendingSyncChanges().isEmpty)
    }
    @Test func deferredModeDoesNotBypassOfflineFailureOrMissingCapability() async throws {
        let root = root(); defer { try? FileManager.default.removeItem(at:root) }
        let library = try library(root:root,validator:DeferredImportValidator())
        await #expect(throws: ProfileLibraryError.invalidContent) { try await library.importLocal(name:"Invalid",content:Data("invalid".utf8),allowUnpreparedResources:true) }
        let strict = try self.library(root:root.appendingPathComponent("strict"),validator:StrictImportValidator())
        await #expect(throws: ProfileLibraryError.deferredValidationUnavailable) { try await strict.importLocal(name:"Unsupported",content:content,allowUnpreparedResources:true) }
        #expect(try await library.records().isEmpty)
        #expect(try await strict.records().isEmpty)
    }
}
