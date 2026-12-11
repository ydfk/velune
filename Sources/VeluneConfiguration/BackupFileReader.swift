import Darwin
import Foundation

public enum BackupFileReader {
    public static func read(_ url: URL) throws -> Data {
        guard url.isFileURL, url.host == nil || url.host == "" || url.host?.lowercased() == "localhost" else { throw BackupError.invalidFile }
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        let descriptor = url.path.withCString { Darwin.open($0, O_RDONLY | O_NOFOLLOW | O_NONBLOCK) }
        guard descriptor >= 0 else { throw BackupError.invalidFile }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        var status = stat()
        guard fstat(descriptor, &status) == 0, status.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
              status.st_size >= BackupCipher.headerBytes + 17 else { throw BackupError.invalidFile }
        guard status.st_size <= BackupCipher.maximumFileBytes else { throw BackupError.limitExceeded }
        var bytes = Data()
        while bytes.count < Int(status.st_size) {
            try Task.checkCancellation()
            let part = try handle.read(upToCount: min(64 * 1024, Int(status.st_size) - bytes.count)) ?? Data()
            guard !part.isEmpty else { throw BackupError.invalidFile }
            bytes.append(part)
        }
        guard try handle.read(upToCount: 1)?.isEmpty != false else { throw BackupError.invalidFile }
        _ = try BackupCipher.validatedHeader(bytes)
        return bytes
    }
}
