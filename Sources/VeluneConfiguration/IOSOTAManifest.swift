import Foundation

/// Apple `itms-services://` OTA `manifest.plist` 解析结果。
public struct IOSOTAManifest: Equatable, Sendable {
    public let bundleIdentifier: String
    public let version: String
    public let buildNumber: Int?
    public let title: String
    public let packageURL: URL
    public let releaseNotes: String?

    public init(
        bundleIdentifier: String,
        version: String,
        buildNumber: Int?,
        title: String,
        packageURL: URL,
        releaseNotes: String? = nil
    ) {
        self.bundleIdentifier = bundleIdentifier
        self.version = version
        self.buildNumber = buildNumber
        self.title = title
        self.packageURL = packageURL
        self.releaseNotes = releaseNotes
    }
}

/// 面向 UI 展示的 iOS 无线安装（OTA）更新候选项。
public struct IOSOTAUpdateCandidate: Equatable, Sendable {
    public let manifest: IOSOTAManifest
    public let manifestURL: URL
    public let installURL: URL

    public init(manifest: IOSOTAManifest, manifestURL: URL, installURL: URL) {
        self.manifest = manifest
        self.manifestURL = manifestURL
        self.installURL = installURL
    }

    public var versionLabel: String {
        if let build = manifest.buildNumber, build > 0 {
            return "v\(manifest.version) (\(build))"
        }
        return "v\(manifest.version)"
    }

    public var identityKey: String {
        if let build = manifest.buildNumber, build > 0 {
            return "ota-\(manifest.version)+\(build)"
        }
        return "ota-\(manifest.version)"
    }
}

public enum IOSOTAManifestError: Error, Equatable, Sendable {
    case invalidManifestURL
    case invalidFormat
    case missingSoftwarePackage
    case insecurePackageURL
    case bundleIdentifierMismatch(expected: String, actual: String)
    case invalidVersion(String)
}

/// 标准 Apple OTA `manifest.plist` 解析与比较工具。
public enum IOSOTAManifestParser {
    public static let defaultBundleIdentifier = "dev.velune"

    /// 校验并构造 `itms-services://?action=download-manifest&url=...` 安装协议链接。
    public static func installURL(forManifestURL manifestURL: URL) throws -> URL {
        guard isSecure(manifestURL) else {
            throw IOSOTAManifestError.invalidManifestURL
        }
        // 与 Apple 文档及 urllib.parse.quote(safe="") 保持一致，对 url 参数做完整 RFC 3986 百分号编码。
        let unreserved = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))
        guard let encoded = manifestURL.absoluteString.addingPercentEncoding(withAllowedCharacters: unreserved),
              let url = URL(string: "itms-services://?action=download-manifest&url=\(encoded)") else {
            throw IOSOTAManifestError.invalidManifestURL
        }
        return url
    }

    /// 校验并规范化用户输入的 HTTPS `manifest.plist` 地址。
    public static func parseManifestURL(_ raw: String) throws -> URL {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed),
              isSecure(url) else {
            throw IOSOTAManifestError.invalidManifestURL
        }
        return url
    }

    private static func isSecure(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https", let host = url.host, !host.isEmpty,
              url.user == nil, url.password == nil, url.fragment == nil else { return false }
        return (1...65535).contains(url.port ?? 443)
    }

    /// 内置私有清单只允许指向本项目本轮的 IPA，保留外部端口。
    public static func matchesPrivateFeed(_ manifest: IOSOTAManifest, at feed: URL) -> Bool {
        guard isSecure(feed), feed.lastPathComponent == "manifest.plist",
              let build = manifest.buildNumber, build > 0, feed.query == nil else { return false }
        let expected = feed.deletingLastPathComponent()
            .appendingPathComponent("releases")
            .appendingPathComponent("\(manifest.version)-\(build)")
            .appendingPathComponent("Velune-\(manifest.version)-iOS-arm64-adhoc.ipa")
        return manifest.packageURL == expected
    }

    /// 解析 Apple 标准 OTA `manifest.plist` XML 数据并校验安全约束。
    public static func parse(
        _ data: Data,
        expectedBundleIdentifier: String = defaultBundleIdentifier
    ) throws -> IOSOTAManifest {
        guard let root = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any],
              let items = root["items"] as? [[String: Any]],
              items.count == 1, let firstItem = items.first,
              let assets = firstItem["assets"] as? [[String: Any]],
              let metadata = firstItem["metadata"] as? [String: Any] else {
            throw IOSOTAManifestError.invalidFormat
        }

        guard let bundleID = (metadata["bundle-identifier"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !bundleID.isEmpty else {
            throw IOSOTAManifestError.invalidFormat
        }
        guard bundleID == expectedBundleIdentifier else {
            throw IOSOTAManifestError.bundleIdentifierMismatch(expected: expectedBundleIdentifier, actual: bundleID)
        }

        guard let version = (metadata["bundle-version"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !version.isEmpty,
              SemanticVersion(parsing: version) != nil else {
            throw IOSOTAManifestError.invalidVersion((metadata["bundle-version"] as? String) ?? "")
        }

        let packages = assets.filter { ($0["kind"] as? String) == "software-package" }
        guard packages.count == 1, let packageAsset = packages.first,
              let rawPackageURL = (packageAsset["url"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              let packageURL = URL(string: rawPackageURL) else {
            throw IOSOTAManifestError.missingSoftwarePackage
        }
        guard isSecure(packageURL) else {
            throw IOSOTAManifestError.insecurePackageURL
        }

        let title = (metadata["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let buildNumber: Int? = {
            if let intValue = metadata["velune-build-number"] as? Int, intValue > 0 {
                return intValue
            }
            if let stringValue = metadata["velune-build-number"] as? String,
               let parsed = Int(stringValue.trimmingCharacters(in: .whitespacesAndNewlines)), parsed > 0 {
                return parsed
            }
            return nil
        }()
        let releaseNotes = (metadata["velune-release-notes"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .nilIfEmpty

        return IOSOTAManifest(
            bundleIdentifier: bundleID,
            version: version,
            buildNumber: buildNumber,
            title: (title?.isEmpty == false ? title! : "Velune"),
            packageURL: packageURL,
            releaseNotes: releaseNotes
        )
    }

    /// 先比较语义化版本号，主版本一致时再比较单调递增构建号。
    public static func isNewer(
        _ manifest: IOSOTAManifest,
        currentVersion: String,
        currentBuild: String
    ) -> Bool {
        guard let candidateVersion = SemanticVersion(parsing: manifest.version),
              let localVersion = SemanticVersion(parsing: currentVersion) else {
            return false
        }
        if candidateVersion != localVersion {
            return candidateVersion > localVersion
        }
        if let candidateBuild = manifest.buildNumber,
           let localBuild = Int(currentBuild.trimmingCharacters(in: .whitespacesAndNewlines)) {
            return candidateBuild > localBuild
        }
        return false
    }
}

private extension String {
    var nilIfEmpty: String? {
        isEmpty ? nil : self
    }
}
