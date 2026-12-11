import Foundation
import Observation

@MainActor @Observable public final class LocalSyncQueueController {
    public private(set) var report: LocalSyncQueueReport?
    public private(set) var failure = false
    public private(set) var isBusy = false
    public private(set) var isStopping = false
    @ObservationIgnored private let service: any LocalSyncQueueReading
    @ObservationIgnored private var operation: UUID?
    @ObservationIgnored private var work: Task<LocalSyncQueueReport, any Error>?
    public init(service: any LocalSyncQueueReading) { self.service = service }
    public func refresh() async {
        guard work == nil, !isStopping else { return }
        let token = UUID(), service = service
        operation = token; isBusy = true; failure = false
        let task = Task { try await service.inspect() }; work = task
        defer { if operation == token { operation = nil; work = nil; isBusy = false } }
        do {
            let value = try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
            try Task.checkCancellation()
            guard operation == token else { return }; report = value
        } catch is CancellationError { return }
        catch { if operation == token { failure = true } }
    }
    public func cancel() async {
        guard !isStopping else { return }
        guard let work else { return }
        operation = nil; isStopping = true; work.cancel()
        _ = await work.result
        self.work = nil; isBusy = false; isStopping = false
    }
}
