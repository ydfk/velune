import Foundation

actor CoreNodeURIConverter: NodeURIConverting {
    private let directory: URL
    init(directory: URL) throws {
        self.directory = directory
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }
    func convert(_ source: Data) async throws -> ConvertedNodeProfile {
        guard !source.isEmpty else { throw NodeURIConversionError(.empty) }
        guard source.count <= ConvertedNodeProfile.maximumInputBytes else { throw NodeURIConversionError(.exceedsLimit) }
        try Task.checkCancellation()
        let workspace = directory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: workspace) }
        // 等待 C 调用真正结束后才清理目录；取消不承诺中断任意内核指令。
        let task = Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            var output = Data(repeating: 0, count: ConvertedNodeProfile.maximumResultBytes)
            let capacity = Int32(output.count)
            let length = output.withUnsafeMutableBytes { destination in
                source.withUnsafeBytes { input in
                    workspace.path.withCString {
                        VeluneConvertNodeURIs(input.baseAddress!.assumingMemoryBound(to: CChar.self), Int32(input.count), $0,
                            destination.baseAddress!.assumingMemoryBound(to: CChar.self), capacity)
                    }
                }
            }
            try Task.checkCancellation()
            guard length > 0, length <= capacity else {
                throw NodeURIConversionError(length == -7 ? .exceedsLimit : .unavailable)
            }
            return Data(output.prefix(Int(length)))
        }
        let reply = try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
        try Task.checkCancellation()
        return try ConvertedNodeProfile.decodeReply(reply, source: source)
    }
}
