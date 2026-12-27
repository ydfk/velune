import CryptoKit
import Darwin
import Foundation

public struct SnapshotResourceLocation: Sendable, Equatable {
    public let filename: String
    public let source: URL
    public let byteCount: Int
    public let digest: String
    public init(filename: String, source: URL, byteCount: Int, digest: String) {
        self.filename = filename; self.source = source; self.byteCount = byteCount; self.digest = digest
    }
}

// 暂存 Geo 数据库与 velune-staged-rules 哈希绑定的大型规则文件；扩展按需流式校验复制。
public enum RuntimeResourceStager {
    public static let geodataFilenames: Set<String> = Set(["geoip", "geosite", "mmdb", "asn"].map {
        SnapshotReader.digest(Data(("geodata\0" + $0).utf8)) + ".dat"
    })

    /// 从编译后的 YAML 中提取全部需暂存的受控文件名（Geo 数据库 + velune-staged-rules 绑定文件）。
    public static func requiredFilenames(in yaml: Data) -> Set<String> {
        var result = geodataFilenames
        guard !yaml.isEmpty,
              let text = String(data: yaml, encoding: .utf8),
              let markerRange = text.range(of: "velune-staged-rules:") else {
            return result
        }
        let tail = text[markerRange.upperBound...]
        for rawLine in tail.split(separator: "\n", omittingEmptySubsequences: false) {
            // 遇到新的顶层 YAML 键时结束读取清单段落。
            if let first = rawLine.first, first != " ", first != "\t", first != "-" {
                break
            }
            let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.hasPrefix("filename:") else { continue }
            var value = trimmed.dropFirst("filename:".count).trimmingCharacters(in: .whitespaces)
            if value.count >= 2,
               (value.first == "'" && value.last == "'") || (value.first == "\"" && value.last == "\"") {
                value = String(value.dropFirst().dropLast())
            }
            if SnapshotResources.accepts(value) {
                result.insert(value)
            }
        }
        return result
    }

    public static func stage(_ resources: [SnapshotResource], in directory: URL, allowedFilenames: Set<String> = geodataFilenames) throws {
        _ = try SnapshotResources.manifests(for: resources)
        let selected = resources.filter { allowedFilenames.contains($0.filename) }
        guard !selected.isEmpty else { return }
        let target = try resourceDirectory(in: directory)
        for resource in selected {
            let destination = target.appendingPathComponent(resource.filename)
            guard !FileManager.default.fileExists(atPath: destination.path) else { throw SnapshotError.revisionCollision }
            #if os(iOS) || os(tvOS)
            try resource.content.write(to: destination, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            #else
            try resource.content.write(to: destination, options: .atomic)
            #endif
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destination.path)
        }
    }

    public static func stage(_ locations: [SnapshotResourceLocation], in directory: URL, allowedFilenames: Set<String> = geodataFilenames) throws {
        let selected = locations.filter { allowedFilenames.contains($0.filename) }
        guard selected.count <= SnapshotResources.maximumCount, Set(selected.map(\.filename)).count == selected.count else { throw SnapshotError.invalidManifest }
        guard !selected.isEmpty else { return }
        let target = try resourceDirectory(in: directory)
        for location in selected {
            guard location.source.isFileURL, location.source.lastPathComponent == location.filename,
                  location.byteCount > 0, location.byteCount <= SnapshotResources.maximumFileSize,
                  location.digest.utf8.count == 64 else { throw SnapshotError.invalidManifest }
            let parent = try location.source.deletingLastPathComponent().resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard parent.isDirectory == true, parent.isSymbolicLink != true else { throw SnapshotError.invalidManifest }
            let inputDescriptor = location.source.path.withCString { Darwin.open($0, O_RDONLY | O_NOFOLLOW) }
            guard inputDescriptor >= 0 else { throw SnapshotError.contentMismatch }
            defer { Darwin.close(inputDescriptor) }
            var info = stat()
            guard fstat(inputDescriptor, &info) == 0, info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
                  info.st_size == off_t(location.byteCount) else { throw SnapshotError.contentMismatch }
            let destination = target.appendingPathComponent(location.filename)
            guard !FileManager.default.fileExists(atPath: destination.path) else { throw SnapshotError.revisionCollision }
            // 全程复用单个 64 KiB 缓冲区先完成流式 SHA-256 校验，避免任何 ObjC autoreleased NSData。
            var buffer = [UInt8](repeating: 0, count: 65536)
            var bytes = 0, hash = SHA256()
            while true {
                let bytesRead = buffer.withUnsafeMutableBytes { raw -> Int in
                    guard let base = raw.baseAddress else { return -1 }
                    while true {
                        let result = Darwin.read(inputDescriptor, base, raw.count)
                        if result < 0 && errno == EINTR { continue }
                        return result
                    }
                }
                if bytesRead < 0 { throw SnapshotError.contentMismatch }
                if bytesRead == 0 { break }
                guard bytesRead <= location.byteCount - bytes else { throw SnapshotError.contentMismatch }
                buffer.withUnsafeBytes { raw in
                    guard let base = raw.baseAddress else { return }
                    hash.update(bufferPointer: UnsafeRawBufferPointer(start: base, count: bytesRead))
                }
                bytes += bytesRead
            }
            let actual = hash.finalize().map { String(format: "%02x", $0) }.joined()
            guard bytes == location.byteCount, actual == location.digest else { throw SnapshotError.contentMismatch }
            var afterInfo = stat()
            guard fstat(inputDescriptor, &afterInfo) == 0,
                  afterInfo.st_dev == info.st_dev,
                  afterInfo.st_ino == info.st_ino,
                  afterInfo.st_size == info.st_size,
                  afterInfo.st_mtimespec.tv_sec == info.st_mtimespec.tv_sec,
                  afterInfo.st_mtimespec.tv_nsec == info.st_mtimespec.tv_nsec else {
                throw SnapshotError.contentMismatch
            }

            // 同卷且源文件已是 0600 私有权限时直接创建硬链接并核对 inode，消除数十兆重复闪存写入。
            if (info.st_mode & 0o777) == 0o600 {
                let linked = location.source.path.withCString { srcPtr in
                    destination.path.withCString { dstPtr in
                        Darwin.link(srcPtr, dstPtr) == 0
                    }
                }
                if linked {
                    var linkedInfo = stat()
                    let validLink = destination.path.withCString { Darwin.lstat($0, &linkedInfo) == 0 }
                        && (linkedInfo.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG)
                        && linkedInfo.st_dev == info.st_dev
                        && linkedInfo.st_ino == info.st_ino
                    guard validLink else {
                        _ = destination.path.withCString { Darwin.unlink($0) }
                        throw SnapshotError.contentMismatch
                    }
                    continue
                }
            }

            // 跨卷或源文件非 0600 时回退到流式复制并二次校验。
            guard Darwin.lseek(inputDescriptor, 0, SEEK_SET) == 0 else { throw SnapshotError.contentMismatch }
            let temporary = target.appendingPathComponent(UUID().uuidString + ".pending")
            defer { try? FileManager.default.removeItem(at: temporary) }
            var attributes: [FileAttributeKey: Any] = [.posixPermissions: 0o600]
            #if os(iOS) || os(tvOS)
            attributes[.protectionKey] = FileProtectionType.completeUntilFirstUserAuthentication
            #endif
            guard FileManager.default.createFile(atPath: temporary.path, contents: nil, attributes: attributes) else { throw SnapshotError.invalidManifest }
            let outputDescriptor = temporary.path.withCString { Darwin.open($0, O_WRONLY | O_NOFOLLOW) }
            guard outputDescriptor >= 0 else { throw SnapshotError.invalidManifest }
            var outputClosed = false
            defer { if !outputClosed { Darwin.close(outputDescriptor) } }
            var copiedBytes = 0, copyHash = SHA256()
            while true {
                let bytesRead = buffer.withUnsafeMutableBytes { raw -> Int in
                    guard let base = raw.baseAddress else { return -1 }
                    while true {
                        let result = Darwin.read(inputDescriptor, base, raw.count)
                        if result < 0 && errno == EINTR { continue }
                        return result
                    }
                }
                if bytesRead < 0 { throw SnapshotError.contentMismatch }
                if bytesRead == 0 { break }
                guard bytesRead <= location.byteCount - copiedBytes else { throw SnapshotError.contentMismatch }
                let writeSucceeded = buffer.withUnsafeBytes { raw -> Bool in
                    guard let base = raw.baseAddress else { return false }
                    copyHash.update(bufferPointer: UnsafeRawBufferPointer(start: base, count: bytesRead))
                    var written = 0
                    while written < bytesRead {
                        let result = Darwin.write(outputDescriptor, base.advanced(by: written), bytesRead - written)
                        if result < 0 {
                            if errno == EINTR { continue }
                            return false
                        }
                        if result == 0 { return false }
                        written += result
                    }
                    return true
                }
                guard writeSucceeded else { throw SnapshotError.invalidManifest }
                copiedBytes += bytesRead
            }
            let copyActual = copyHash.finalize().map { String(format: "%02x", $0) }.joined()
            guard copiedBytes == location.byteCount, copyActual == location.digest else { throw SnapshotError.contentMismatch }
            while Darwin.fsync(outputDescriptor) < 0 {
                if errno == EINTR { continue }
                throw SnapshotError.invalidManifest
            }
            Darwin.close(outputDescriptor)
            outputClosed = true
            try FileManager.default.moveItem(at: temporary, to: destination)
        }
    }

    private static func resourceDirectory(in directory: URL) throws -> URL {
        guard directory.isFileURL else { throw SnapshotError.invalidManifest }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let values = try directory.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard values.isDirectory == true, values.isSymbolicLink != true else { throw SnapshotError.invalidManifest }
        let target = directory.appendingPathComponent("resources", isDirectory: true)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let actual = try target.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard actual.isDirectory == true, actual.isSymbolicLink != true else { throw SnapshotError.invalidManifest }
        return target
    }
}
