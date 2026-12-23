import Darwin
import Foundation

public enum LocalResourceFileError: Error { case invalidFile, exceedsLimit }

// 只读取用户明确选择的常规文件；有界复制后关闭访问，不保留外部书签或路径。
public enum LocalResourceFileReader {
    public static func read(_ url: URL, maximumBytes: Int) throws -> Data {
        guard maximumBytes > 0, maximumBytes <= SnapshotResources.maximumFileSize,
              url.isFileURL, url.host == nil || url.host == "" || url.host?.lowercased() == "localhost" else { throw LocalResourceFileError.invalidFile }
        try Task.checkCancellation()
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        let descriptor = url.path.withCString { Darwin.open($0, O_RDONLY | O_NOFOLLOW | O_NONBLOCK) }
        guard descriptor >= 0 else { throw LocalResourceFileError.invalidFile }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true); defer { try? handle.close() }
        var status = stat()
        guard fstat(descriptor, &status) == 0, status.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG), status.st_size > 0 else { throw LocalResourceFileError.invalidFile }
        guard status.st_size <= maximumBytes else { throw LocalResourceFileError.exceedsLimit }
        var content = Data()
        while content.count < Int(status.st_size) {
            try Task.checkCancellation()
            let part = try handle.read(upToCount: min(64 * 1024, Int(status.st_size) - content.count)) ?? Data()
            guard !part.isEmpty else { throw LocalResourceFileError.invalidFile }
            content.append(part)
        }
        guard try handle.read(upToCount: 1)?.isEmpty != false else { throw LocalResourceFileError.invalidFile }
        try Task.checkCancellation()
        return content
    }
    public static func readCancellable(_ url: URL, maximumBytes: Int) async throws -> Data {
        try Task.checkCancellation()
        let task = Task.detached { try read(url, maximumBytes: maximumBytes) }
        let content = try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
        try Task.checkCancellation()
        return content
    }
}
