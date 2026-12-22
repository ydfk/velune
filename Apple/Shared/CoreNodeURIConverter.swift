import Foundation

actor CoreNodeURIConverter: NodeURIConverting {
    private let directory: URL
    private let executor: any CoreOperationExecuting

    init(directory: URL, executor: any CoreOperationExecuting = InProcessCoreExecutor()) throws {
        self.directory = directory
        self.executor = executor
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }

    func convert(_ source: Data) async throws -> ConvertedNodeProfile {
        guard !source.isEmpty else { throw NodeURIConversionError(.empty) }
        guard source.count <= ConvertedNodeProfile.maximumInputBytes else { throw NodeURIConversionError(.exceedsLimit) }
        try Task.checkCancellation()
        let workspace = directory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: workspace) }
        let reply = try await executor.convertNodeURIs(source: source, workspace: workspace)
        try Task.checkCancellation()
        return try ConvertedNodeProfile.decodeReply(reply, source: source)
    }
}
