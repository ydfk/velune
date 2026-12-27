import Foundation

/// 语义化版本号解析与比较（支持 `0.1.0`、`v0.1.0`、`ios-v0.1.0`、`macos-v0.1.0` 等标签）。
public struct SemanticVersion: Comparable, Equatable, Hashable, Sendable, CustomStringConvertible {
    public let major: Int
    public let minor: Int
    public let patch: Int
    public let prerelease: [String]

    public var description: String {
        let base = "\(major).\(minor).\(patch)"
        return prerelease.isEmpty ? base : "\(base)-\(prerelease.joined(separator: "."))"
    }

    public init(major: Int, minor: Int, patch: Int, prerelease: [String] = []) {
        self.major = major
        self.minor = minor
        self.patch = patch
        self.prerelease = prerelease
    }

    public init?(parsing raw: String) {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        for prefix in ["ios-v", "macos-v", "v", "V"] {
            if text.hasPrefix(prefix) {
                text.removeFirst(prefix.count)
                break
            }
        }
        // 忽略 build metadata（+xxx）
        if let plusIndex = text.firstIndex(of: "+") {
            text = String(text[..<plusIndex])
        }
        var preParts: [String] = []
        if let dashIndex = text.firstIndex(of: "-") {
            let preText = String(text[text.index(after: dashIndex)...])
            text = String(text[..<dashIndex])
            guard !preText.isEmpty else { return nil }
            preParts = preText.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
            if preParts.contains(where: \.isEmpty) { return nil }
        }
        let numbers = text.split(separator: ".", omittingEmptySubsequences: false)
        guard numbers.count == 3,
              let major = Int(numbers[0]), major >= 0,
              let minor = Int(numbers[1]), minor >= 0,
              let patch = Int(numbers[2]), patch >= 0 else {
            return nil
        }
        self.init(major: major, minor: minor, patch: patch, prerelease: preParts)
    }

    public static func < (lhs: SemanticVersion, rhs: SemanticVersion) -> Bool {
        if lhs.major != rhs.major { return lhs.major < rhs.major }
        if lhs.minor != rhs.minor { return lhs.minor < rhs.minor }
        if lhs.patch != rhs.patch { return lhs.patch < rhs.patch }
        if lhs.prerelease.isEmpty && rhs.prerelease.isEmpty { return false }
        if lhs.prerelease.isEmpty { return false }
        if rhs.prerelease.isEmpty { return true }

        let count = max(lhs.prerelease.count, rhs.prerelease.count)
        for index in 0..<count {
            if index >= lhs.prerelease.count { return true }
            if index >= rhs.prerelease.count { return false }
            let left = lhs.prerelease[index]
            let right = rhs.prerelease[index]
            if left == right { continue }
            switch (Int(left), Int(right)) {
            case (let l?, let r?):
                return l < r
            case (_?, nil):
                return true
            case (nil, _?):
                return false
            case (nil, nil):
                return left < right
            }
        }
        return false
    }
}

/// GitHub Release 精简元数据（仅保留版本检查与跳转所需的公开字段）。
public struct GitHubReleaseSummary: Codable, Equatable, Sendable {
    public let tagName: String
    public let name: String
    public let htmlURL: URL
    public let draft: Bool
    public let prerelease: Bool
    public let publishedAt: Date?

    public var version: SemanticVersion? {
        SemanticVersion(parsing: tagName)
    }

    public var versionLabel: String {
        if let version {
            return "v\(version.description)"
        }
        return tagName
    }

    enum CodingKeys: String, CodingKey {
        case tagName = "tag_name"
        case name
        case htmlURL = "html_url"
        case draft
        case prerelease
        case publishedAt = "published_at"
    }

    public init(tagName: String, name: String, htmlURL: URL, draft: Bool = false, prerelease: Bool = false, publishedAt: Date? = nil) {
        self.tagName = tagName
        self.name = name
        self.htmlURL = htmlURL
        self.draft = draft
        self.prerelease = prerelease
        self.publishedAt = publishedAt
    }
}

/// 跨平台发版标签过滤与新版本判定（严格隔离 `ios-v*` 与 `macos-v*` / `macos-appcast`）。
public enum ReleaseUpdateEvaluator {
    public static func latestIOSRelease(
        from releases: [GitHubReleaseSummary],
        currentVersion: String
    ) -> (latest: GitHubReleaseSummary?, hasUpdate: Bool) {
        let candidates = releases.compactMap { release -> (GitHubReleaseSummary, SemanticVersion)? in
            guard !release.draft, !release.prerelease, release.tagName.hasPrefix("ios-v"),
                  let version = SemanticVersion(parsing: release.tagName), version.prerelease.isEmpty else {
                return nil
            }
            return (release, version)
        }
        guard let best = candidates.max(by: { $0.1 < $1.1 }) else {
            return (nil, false)
        }
        guard let current = SemanticVersion(parsing: currentVersion) else {
            return (best.0, false)
        }
        return (best.0, best.1 > current)
    }
}
