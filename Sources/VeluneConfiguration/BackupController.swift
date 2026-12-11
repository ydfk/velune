import Foundation
import Observation

public enum BackupPhase: Sendable { case ready, encrypting, exportReady, reading, preview, restoring, restored }
private enum BackupOutcome: Sendable {
    case sources(BackupSources), exported(Data), preview(BackupArchive), restored(BackupRestoreResult)
}

@MainActor @Observable public final class BackupController {
    public private(set) var phase = BackupPhase.ready
    public private(set) var isBusy = false
    public private(set) var isStopping = false
    public private(set) var profiles: [ProfileRecord] = []
    public private(set) var activeBinding: LibrarySyncBinding?
    public private(set) var encryptedExport: Data?
    public private(set) var preview: BackupArchive?
    public private(set) var result: BackupRestoreResult?
    public private(set) var failure: (any Error)?
    @ObservationIgnored private let service: BackupService
    @ObservationIgnored private let changed: (@MainActor () async -> Void)?
    @ObservationIgnored private var operation: UUID?
    @ObservationIgnored private var work: Task<BackupOutcome, any Error>?
    @ObservationIgnored private var cancelling = false
    @ObservationIgnored private var finishing = false
    @ObservationIgnored private var drain: [CheckedContinuation<Void, Never>] = []
    public init(service: BackupService, changed: (@MainActor () async -> Void)? = nil) { self.service = service; self.changed = changed }
    public func loadSources() async { await run(.ready) { .sources(try await $0.sources()) } }
    public func export(selecting ids: Set<UUID>, password: String) async {
        guard !isBusy, !isStopping else { return }
        encryptedExport = nil
        await run(.encrypting) { .exported(try await $0.export(selecting: ids, password: password)) }
    }
    public func read(_ url: URL, password: String) async {
        guard !isBusy, !isStopping else { return }
        preview = nil; result = nil
        await run(.reading) { .preview(try await $0.read(url, password: password)) }
    }
    public func restore(selecting ids: Set<UUID>, joinCurrentSync: Bool) async {
        guard let preview else { return }
        let binding = activeBinding
        await run(.restoring) { .restored(try await $0.restore(preview, selecting: ids, joinCurrentSync: joinCurrentSync, expectedBinding: binding)) }
    }
    public func cancel() async {
        guard !isStopping else { return }
        isStopping = true
        defer { isStopping = false }
        if finishing { await withCheckedContinuation { drain.append($0) }; return }
        guard let work, let token = operation else { return }
        cancelling = true; work.cancel()
        let outcome = await work.result
        await finish(token, outcome: outcome)
        if finishing { await withCheckedContinuation { drain.append($0) } }
    }
    public func clearSensitiveData() {
        guard !isBusy, !isStopping else { return }
        encryptedExport = nil; preview = nil; failure = nil
        if phase != .restored { phase = .ready }
    }
    public func exportFinished(error: (any Error)? = nil) {
        guard !isBusy else { return }
        encryptedExport = nil; failure = error; phase = .ready
    }
    private func run(_ next: BackupPhase, action: @escaping @Sendable (BackupService) async throws -> BackupOutcome) async {
        guard !isBusy, !isStopping else { return }
        let token = UUID(), service = service
        isBusy = true; phase = next; failure = nil; cancelling = false; operation = token
        let task = Task { try await action(service) }; work = task
        await finish(token, outcome: task.result)
    }
    private func finish(_ token: UUID, outcome: Result<BackupOutcome, any Error>) async {
        guard operation == token else { return }
        operation = nil; work = nil; finishing = true
        defer {
            finishing = false; isBusy = false; cancelling = false
            let waiters = drain; drain.removeAll(); for waiter in waiters { waiter.resume() }
        }
        switch outcome {
        case .success(.restored(let restored)):
            // 数据已提交时，迟到的取消也必须显示成功，防止用户误以为没有恢复而重复操作。
            result = restored; preview = nil; phase = .restored
            await changed?()
            do { let sources = try await service.sources(); profiles = sources.profiles; activeBinding = sources.activeBinding }
            catch { failure = error }
        case .success(let value) where !cancelling:
            switch value {
            case .sources(let sources): profiles = sources.profiles; activeBinding = sources.activeBinding; phase = .ready
            case .exported(let data): encryptedExport = data; phase = .exportReady
            case .preview(let archive): preview = archive; phase = .preview
            case .restored: break
            }
        case .failure(let error) where !(error is CancellationError) && !cancelling:
            failure = error; phase = preview == nil ? .ready : .preview
        default: phase = preview == nil ? .ready : .preview
        }
    }
}
