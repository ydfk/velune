import Foundation

// 每次读取独立协调器；只有 cancel 跨线程调用，Foundation 明确支持这一用法。
final class BackupFileAccess: @unchecked Sendable {
    private let coordinator = NSFileCoordinator(filePresenter: nil)
    private let url: URL
    init(url: URL) { self.url = url }
    func cancel() { coordinator.cancel() }
    func read() throws -> Data {
        try Task.checkCancellation()
        guard url.isFileURL, url.host == nil || url.host == "" || url.host?.lowercased() == "localhost" else { throw BackupError.invalidFile }
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        guard try url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true else { throw BackupError.invalidFile }
        var outcome: Result<Data, any Error>?, coordinationError: NSError?
        try Task.checkCancellation()
        coordinator.coordinate(readingItemAt: url, options: .withoutChanges, error: &coordinationError) { located in
            outcome = Result {
                try Task.checkCancellation()
                return try BackupFileReader.read(located)
            }
        }
        try Task.checkCancellation()
        if let coordinationError {
            if coordinationError.domain == NSCocoaErrorDomain, coordinationError.code == NSUserCancelledError { throw CancellationError() }
            throw coordinationError
        }
        guard let outcome else { throw BackupError.invalidFile }
        return try outcome.get()
    }
}
