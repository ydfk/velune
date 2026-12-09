import Darwin
import Foundation

// 标识独立于可备份资料库。恢复资料到新设备时，不能复用旧设备的计数分量。
struct LibrarySyncReplicaIdentity {
    let root: URL
    func load(binding: LibrarySyncBinding) throws -> UUID {
        var directory = root.appendingPathComponent("sync-replicas", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var excluded = URLResourceValues(); excluded.isExcludedFromBackup = true
        try directory.setResourceValues(excluded)
        #if os(iOS) || os(tvOS)
        try FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: directory.path)
        #endif
        let file = directory.appendingPathComponent(binding.accountStorageID + "." + binding.spaceID.uuidString.lowercased())
        let value = UUID()
        let descriptor = open(file.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        if descriptor >= 0 {
            defer { close(descriptor) }
            let bytes = Data(value.uuidString.lowercased().utf8)
            let written = bytes.withUnsafeBytes { write(descriptor, $0.baseAddress, $0.count) }
            guard written == bytes.count, fsync(descriptor) == 0 else { throw LibrarySyncError.invalidMembership }
            return value
        }
        guard errno == EEXIST else { throw LibrarySyncError.invalidMembership }
        let input = open(file.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard input >= 0 else { throw LibrarySyncError.invalidMembership }
        defer { close(input) }
        var metadata = stat()
        guard fstat(input, &metadata) == 0, metadata.st_mode & S_IFMT == S_IFREG, metadata.st_size == 36 else { throw LibrarySyncError.invalidMembership }
        var bytes = [UInt8](repeating: 0, count: 37)
        let count = read(input, &bytes, bytes.count)
        guard count == 36, let text = String(bytes: bytes.prefix(count), encoding: .utf8),
              let id = UUID(uuidString: text), id.uuidString.lowercased() == text else { throw LibrarySyncError.invalidMembership }
        return id
    }
}
