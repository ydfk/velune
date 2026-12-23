import Foundation

public struct SnapshotResource: Sendable, Equatable {
    public let filename: String
    public let content: Data

    public init(filename: String, content: Data) {
        self.filename = filename
        self.content = content
    }
}

struct SnapshotResourceManifest: Codable, Equatable {
    let filename: String
    let byteCount: Int
    let digest: String
}

enum SnapshotResources {
    #if os(macOS)
    static let maximumCount = 512
    static let maximumFileSize = 128 * 1024 * 1024
    static let maximumTotalSize = 512 * 1024 * 1024
    #else
    static let maximumCount = 256
    static let maximumFileSize = 64 * 1024 * 1024
    static let maximumTotalSize = 256 * 1024 * 1024
    #endif

    // 文件名由资源标识的 SHA-256 生成，不把订阅路径或 provider 名称当作本机路径。
    static func accepts(_ filename: String) -> Bool {
        guard filename.utf8.count == 68, filename.hasSuffix(".dat") else { return false }
        return filename.prefix(64).utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    static func validate(_ resources: [SnapshotResourceManifest]) throws {
        guard resources.count <= maximumCount,
              Set(resources.map(\.filename)).count == resources.count else { throw SnapshotError.invalidManifest }
        var total = 0
        for resource in resources {
            guard accepts(resource.filename), resource.byteCount > 0,
                  resource.byteCount <= maximumFileSize,
                  resource.byteCount <= maximumTotalSize - total else { throw SnapshotError.invalidManifest }
            total += resource.byteCount
        }
    }

    static func manifests(for resources: [SnapshotResource]) throws -> [SnapshotResourceManifest] {
        let manifests = resources.map {
            SnapshotResourceManifest(filename: $0.filename, byteCount: $0.content.count, digest: SnapshotReader.digest($0.content))
        }
        try validate(manifests)
        return manifests
    }
}
