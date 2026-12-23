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
            let descriptor = location.source.path.withCString { Darwin.open($0, O_RDONLY | O_NOFOLLOW) }
            guard descriptor >= 0 else { throw SnapshotError.contentMismatch }
            let input = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
            defer { try? input.close() }
            var info = stat()
            guard fstat(descriptor, &info) == 0, info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
                  info.st_size == off_t(location.byteCount) else { throw SnapshotError.contentMismatch }
            let destination = target.appendingPathComponent(location.filename)
            guard !FileManager.default.fileExists(atPath: destination.path) else { throw SnapshotError.revisionCollision }
            let temporary = target.appendingPathComponent(UUID().uuidString + ".pending")
            defer { try? FileManager.default.removeItem(at: temporary) }
            var attributes: [FileAttributeKey: Any] = [.posixPermissions: 0o600]
            #if os(iOS) || os(tvOS)
            attributes[.protectionKey] = FileProtectionType.completeUntilFirstUserAuthentication
            #endif
            guard FileManager.default.createFile(atPath: temporary.path, contents: nil, attributes: attributes) else { throw SnapshotError.invalidManifest }
            let output = try FileHandle(forWritingTo: temporary)
            defer { try? output.close() }
            var bytes = 0, hash = SHA256()
            var finished = false
            while !finished {
                try autoreleasepool {
                    guard let chunk = try input.read(upToCount: 65536), !chunk.isEmpty else {
                        finished = true
                        return
                    }
                    guard chunk.count <= location.byteCount - bytes else { throw SnapshotError.contentMismatch }
                    bytes += chunk.count; hash.update(data: chunk)
                    try output.write(contentsOf: chunk)
                }
            }
            let actual = hash.finalize().map { String(format: "%02x", $0) }.joined()
            guard bytes == location.byteCount, actual == location.digest else { throw SnapshotError.contentMismatch }
            try output.synchronize(); try output.close(); try input.close()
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
