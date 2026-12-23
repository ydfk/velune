import Foundation

/// 本地 Geo 基线数据库状态条目，供设置页展示与手动维护。
public struct GeoBaselineStatus: Identifiable, Sendable, Equatable {
    public var id: String { name }
    public let name: String
    public let filename: String
    public let displayName: String
    public let byteCount: Int?
    public let updatedAt: Date?
    public let isBundled: Bool

    public init(name: String, filename: String, displayName: String, byteCount: Int?, updatedAt: Date?, isBundled: Bool = false) {
        self.name = name
        self.filename = filename
        self.displayName = displayName
        self.byteCount = byteCount
        self.updatedAt = updatedAt
        self.isBundled = isBundled
    }

    public var isCached: Bool { byteCount != nil }
}

/// 公共 Geo 资源本地基线查询接口；默认优先使用本机缓存或应用内置基线，避免每次准备都联网探测订阅自定义地址。
public protocol GeoBaselineProviding: Sendable {
    func asset(for name: String, sourceURL: String) async -> Data?
    func preferredAsset(for name: String, sourceURL: String, preferLocalOverCustom: Bool) async -> Data?
    func store(name: String, sourceURL: String, data: Data) async
    func fallbackAsset(for name: String) async -> Data?
    func storeFallback(name: String, data: Data) async
}

public extension GeoBaselineProviding {
    func preferredAsset(for name: String, sourceURL: String, preferLocalOverCustom: Bool) async -> Data? {
        if preferLocalOverCustom {
            if let local = await fallbackAsset(for: name) { return local }
        }
        return await asset(for: name, sourceURL: sourceURL)
    }
    func store(name: String, sourceURL: String, data: Data) async {}
    func fallbackAsset(for name: String) async -> Data? { nil }
    func storeFallback(name: String, data: Data) async {}
}

public struct GeoBaselineStore: GeoBaselineProviding {
    /// 与 Mihomo 默认公共资产源及常用国内可达镜像匹配的固定地址。
    private static let defaultPublicSources: [String: Set<String>] = [
        "geosite": [
            "https://github.com/MetaCubeX/meta-rules-dat/releases/download/latest/geosite.dat",
            "https://testingcf.jsdelivr.net/gh/MetaCubeX/meta-rules-dat@release/geosite.dat",
            "https://fastly.jsdelivr.net/gh/MetaCubeX/meta-rules-dat@release/geosite.dat",
            "https://gcore.jsdelivr.net/gh/MetaCubeX/meta-rules-dat@release/geosite.dat",
            "https://cdn.jsdelivr.net/gh/MetaCubeX/meta-rules-dat@release/geosite.dat",
            "https://raw.gitmirror.com/MetaCubeX/meta-rules-dat/release/geosite.dat"
        ],
        "geoip": [
            "https://github.com/MetaCubeX/meta-rules-dat/releases/download/latest/geoip.dat",
            "https://testingcf.jsdelivr.net/gh/MetaCubeX/meta-rules-dat@release/geoip.dat",
            "https://fastly.jsdelivr.net/gh/MetaCubeX/meta-rules-dat@release/geoip.dat",
            "https://gcore.jsdelivr.net/gh/MetaCubeX/meta-rules-dat@release/geoip.dat",
            "https://cdn.jsdelivr.net/gh/MetaCubeX/meta-rules-dat@release/geoip.dat",
            "https://raw.gitmirror.com/MetaCubeX/meta-rules-dat/release/geoip.dat"
        ],
        "mmdb": [
            "https://github.com/MetaCubeX/meta-rules-dat/releases/download/latest/geoip.metadb",
            "https://testingcf.jsdelivr.net/gh/MetaCubeX/meta-rules-dat@release/geoip.metadb",
            "https://fastly.jsdelivr.net/gh/MetaCubeX/meta-rules-dat@release/geoip.metadb",
            "https://gcore.jsdelivr.net/gh/MetaCubeX/meta-rules-dat@release/geoip.metadb",
            "https://cdn.jsdelivr.net/gh/MetaCubeX/meta-rules-dat@release/geoip.metadb",
            "https://raw.gitmirror.com/MetaCubeX/meta-rules-dat/release/geoip.metadb",
            "https://github.com/MetaCubeX/meta-rules-dat/releases/download/latest/country.mmdb",
            "https://testingcf.jsdelivr.net/gh/MetaCubeX/meta-rules-dat@release/country.mmdb",
            "https://fastly.jsdelivr.net/gh/MetaCubeX/meta-rules-dat@release/country.mmdb",
            "https://gcore.jsdelivr.net/gh/MetaCubeX/meta-rules-dat@release/country.mmdb",
            "https://cdn.jsdelivr.net/gh/MetaCubeX/meta-rules-dat@release/country.mmdb",
            "https://raw.gitmirror.com/MetaCubeX/meta-rules-dat/release/country.mmdb"
        ],
        "asn": [
            "https://github.com/MetaCubeX/meta-rules-dat/releases/download/latest/GeoLite2-ASN.mmdb",
            "https://testingcf.jsdelivr.net/gh/MetaCubeX/meta-rules-dat@release/GeoLite2-ASN.mmdb",
            "https://fastly.jsdelivr.net/gh/MetaCubeX/meta-rules-dat@release/GeoLite2-ASN.mmdb",
            "https://gcore.jsdelivr.net/gh/MetaCubeX/meta-rules-dat@release/GeoLite2-ASN.mmdb",
            "https://cdn.jsdelivr.net/gh/MetaCubeX/meta-rules-dat@release/GeoLite2-ASN.mmdb",
            "https://raw.gitmirror.com/MetaCubeX/meta-rules-dat/release/GeoLite2-ASN.mmdb"
        ]
    ]

    public static let managedAssets: [(name: String, filename: String, displayName: String)] = [
        ("geoip", "GeoIP.dat", "GeoIP 数据库"),
        ("geosite", "GeoSite.dat", "GeoSite 域名库"),
        ("mmdb", "Country.mmdb", "Country / MetaDB 库"),
        ("asn", "ASN.mmdb", "ASN 自治域库")
    ]

    private static let canonicalFilenames: [String: String] = [
        "geosite": "GeoSite.dat",
        "geoip": "GeoIP.dat",
        "mmdb": "Country.mmdb",
        "asn": "ASN.mmdb"
    ]

    private let cacheDirectory: URL?
    private let bundleDirectory: URL?

    public init(cacheDirectory: URL? = nil, bundleDirectory: URL? = nil) {
        self.cacheDirectory = cacheDirectory
        self.bundleDirectory = bundleDirectory
    }

    public static func isDefaultPublicSource(name: String, sourceURL: String) -> Bool {
        guard let allowed = defaultPublicSources[name] else { return false }
        return allowed.contains(sourceURL.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// 按国内直连稳定性返回 MetaCubeX 官方公共 Geo 数据库的镜像回退列表。
    public static func publicMirrorURLs(for name: String, preferredFilename: String? = nil) -> [URL] {
        let filenames: [String]
        switch name {
        case "geoip":
            filenames = ["geoip.dat"]
        case "geosite":
            filenames = ["geosite.dat"]
        case "mmdb":
            if preferredFilename?.lowercased() == "country.mmdb" {
                filenames = ["country.mmdb", "geoip.metadb"]
            } else {
                filenames = ["geoip.metadb", "country.mmdb"]
            }
        case "asn":
            filenames = ["GeoLite2-ASN.mmdb"]
        default:
            return []
        }

        var result: [URL] = []
        var seen = Set<String>()
        func append(_ raw: String) {
            guard let url = URL(string: raw), seen.insert(url.absoluteString).inserted else { return }
            result.append(url)
        }

        let mirrorBases = [
            "https://testingcf.jsdelivr.net/gh/MetaCubeX/meta-rules-dat@release/",
            "https://fastly.jsdelivr.net/gh/MetaCubeX/meta-rules-dat@release/",
            "https://gcore.jsdelivr.net/gh/MetaCubeX/meta-rules-dat@release/",
            "https://cdn.jsdelivr.net/gh/MetaCubeX/meta-rules-dat@release/",
            "https://gh-proxy.com/https://github.com/MetaCubeX/meta-rules-dat/releases/download/latest/",
            "https://ghfast.top/https://github.com/MetaCubeX/meta-rules-dat/releases/download/latest/",
            "https://github.com/MetaCubeX/meta-rules-dat/releases/download/latest/",
            "https://raw.gitmirror.com/MetaCubeX/meta-rules-dat/release/"
        ]
        for filename in filenames {
            for base in mirrorBases {
                append(base + filename)
            }
        }
        return result
    }

    /// 预检 Geo 数据库字节形态，拒绝 HTML/XML/JSON 错误页或明显损坏内容，避免毒化本地基线缓存。
    public static func isPlausibleAsset(name: String, data: Data) -> Bool {
        guard data.count >= 256, data.count <= SnapshotResources.maximumFileSize else { return false }
        let head = data.prefix(256).drop(while: { $0 == 0x20 || $0 == 0x09 || $0 == 0x0D || $0 == 0x0A })
        guard let first = head.first else { return false }
        // 拒绝常见的 HTML/XML/JSON 文本错误页（'<', '{', '['）。
        if first == 0x3C || first == 0x7B || first == 0x5B { return false }
        switch name {
        case "mmdb", "asn":
            let magic = Data([0xAB, 0xCD, 0xEF]) + Data("MaxMind.com".utf8)
            return data.range(of: magic) != nil
        case "geoip", "geosite":
            return data.first == 0x0A
        default:
            return false
        }
    }

    public func asset(for name: String, sourceURL: String) async -> Data? {
        guard Self.isDefaultPublicSource(name: name, sourceURL: sourceURL) else { return nil }
        return readCachedOrBundled(name: name)
    }

    public func preferredAsset(for name: String, sourceURL: String, preferLocalOverCustom: Bool) async -> Data? {
        if preferLocalOverCustom {
            return readCachedOrBundled(name: name)
        }
        return await asset(for: name, sourceURL: sourceURL)
    }

    public func store(name: String, sourceURL: String, data: Data) async {
        guard Self.isDefaultPublicSource(name: name, sourceURL: sourceURL) else { return }
        try? store(name: name, data: data)
    }

    /// 当订阅内自定义 geox-url 直连超时或不可达时，读取本机已校验基线作为应急回退。
    public func fallbackAsset(for name: String) async -> Data? {
        readCachedOrBundled(name: name)
    }

    public func storeFallback(name: String, data: Data) async {
        try? store(name: name, data: data)
    }

    /// 返回 4 类 Geo 数据库在本机基线缓存目录或应用内置目录中的大小、来源与更新时间状态。
    public func statusList() -> [GeoBaselineStatus] {
        Self.managedAssets.map { item in
            let roots: [(URL, Bool)] = [
                cacheDirectory.map { ($0, false) },
                bundleDirectory.map { ($0, true) }
            ].compactMap { $0 }
            for (root, isBundled) in roots {
                let fileURL = root.appendingPathComponent(item.filename)
                let manifestURL = root.appendingPathComponent(item.filename + ".sha256")
                guard FileManager.default.fileExists(atPath: fileURL.path),
                      FileManager.default.fileExists(atPath: manifestURL.path),
                      let values = try? fileURL.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey, .isSymbolicLinkKey]),
                      values.isRegularFile == true,
                      values.isSymbolicLink != true,
                      let size = values.fileSize,
                      size > 0,
                      size <= SnapshotResources.maximumFileSize else {
                    continue
                }
                return GeoBaselineStatus(
                    name: item.name,
                    filename: item.filename,
                    displayName: item.displayName,
                    byteCount: size,
                    updatedAt: values.contentModificationDate,
                    isBundled: isBundled
                )
            }
            return GeoBaselineStatus(name: item.name, filename: item.filename, displayName: item.displayName, byteCount: nil, updatedAt: nil, isBundled: false)
        }
    }

    /// 通过系统文件选择器导入用户本地已有的 Geo 数据库文件并写入 SHA-256 清单。
    public func importLocalFile(_ url: URL, for name: String) throws {
        guard Self.canonicalFilenames[name] != nil else { throw SnapshotError.invalidManifest }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true else { throw SnapshotError.invalidManifest }
        if let size = values.fileSize, size > SnapshotResources.maximumFileSize {
            throw SnapshotError.oversizedContent
        }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let bytes = try handle.read(upToCount: SnapshotResources.maximumFileSize + 1) ?? Data()
        guard !bytes.isEmpty, bytes.count <= SnapshotResources.maximumFileSize else {
            throw SnapshotError.oversizedContent
        }
        try store(name: name, data: bytes)
    }

    /// 清除本机缓存的 Geo 基线文件（不影响已发布的快照）。
    public func removeAllCached() throws {
        guard let cacheDirectory else { return }
        for item in Self.managedAssets {
            let fileURL = cacheDirectory.appendingPathComponent(item.filename)
            let manifestURL = cacheDirectory.appendingPathComponent(item.filename + ".sha256")
            if FileManager.default.fileExists(atPath: fileURL.path) {
                try FileManager.default.removeItem(at: fileURL)
            }
            if FileManager.default.fileExists(atPath: manifestURL.path) {
                try FileManager.default.removeItem(at: manifestURL)
            }
        }
    }

    /// 后台原子更新默认公共 Geo 基线；校验失败不会覆盖原有可用文件。
    public func store(name: String, data: Data) throws {
        guard let cacheDirectory,
              let filename = Self.canonicalFilenames[name],
              !data.isEmpty,
              data.count <= SnapshotResources.maximumFileSize else {
            throw SnapshotError.oversizedContent
        }
        guard Self.isPlausibleAsset(name: name, data: data) else {
            throw SnapshotError.invalidManifest
        }
        try FileManager.default.createDirectory(at: cacheDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let destination = cacheDirectory.appendingPathComponent(filename)
        let manifestURL = cacheDirectory.appendingPathComponent(filename + ".sha256")
        let digest = SnapshotReader.digest(data)
        #if os(iOS) || os(tvOS)
        try data.write(to: destination, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        try Data(digest.utf8).write(to: manifestURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        #else
        try data.write(to: destination, options: .atomic)
        try Data(digest.utf8).write(to: manifestURL, options: .atomic)
        #endif
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destination.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: manifestURL.path)
    }

    private func readCachedOrBundled(name: String) -> Data? {
        guard let filename = Self.canonicalFilenames[name] else { return nil }
        for (index, root) in [cacheDirectory, bundleDirectory].compactMap({ $0 }).enumerated() {
            let fileURL = root.appendingPathComponent(filename)
            let manifestURL = root.appendingPathComponent(filename + ".sha256")
            guard let bytes = try? readVerifiedAsset(fileURL, manifestURL: manifestURL) else { continue }
            guard Self.isPlausibleAsset(name: name, data: bytes) else {
                // 自动清理已被损坏或误写入 HTML 错误页的本机缓存文件，避免持续毒化后续准备流程。
                if index == 0, cacheDirectory != nil {
                    try? FileManager.default.removeItem(at: fileURL)
                    try? FileManager.default.removeItem(at: manifestURL)
                }
                continue
            }
            return bytes
        }
        return nil
    }

    private func readVerifiedAsset(_ fileURL: URL, manifestURL: URL) throws -> Data {
        let values = try fileURL.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true else { throw SnapshotError.invalidManifest }
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }
        let bytes = try handle.read(upToCount: SnapshotResources.maximumFileSize + 1) ?? Data()
        guard !bytes.isEmpty, bytes.count <= SnapshotResources.maximumFileSize else { throw SnapshotError.oversizedContent }
        guard let expectedRaw = try? String(contentsOf: manifestURL, encoding: .utf8) else {
            throw SnapshotError.invalidManifest
        }
        let expected = expectedRaw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard expected.count == 64, SnapshotReader.digest(bytes) == expected else {
            throw SnapshotError.contentMismatch
        }
        return bytes
    }
}
