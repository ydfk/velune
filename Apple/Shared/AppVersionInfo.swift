import Foundation

/// 统一读取并格式化应用与内核版本信息，供双端关于页、侧边栏与菜单栏复用。
enum AppVersionInfo {
    static let mihomoVersion = "1.19.34"
    static let repositoryURL = URL(string: "https://github.com/ydfk/velune")!
    static let coreSourceURL = URL(string: "https://github.com/MetaCubeX/mihomo/tree/v1.19.34")!

    static func shortVersion(bundle: Bundle = .main) -> String {
        let raw = (bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return (raw?.isEmpty == false) ? raw! : "0.1.0"
    }

    static func buildNumber(bundle: Bundle = .main) -> String {
        let raw = (bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return (raw?.isEmpty == false) ? raw! : "1"
    }

    static var shortLabel: String {
        "v\(shortVersion())"
    }

    static var displayVersion: String {
        let version = shortVersion()
        let build = buildNumber()
        return build.isEmpty ? "v\(version)" : "v\(version) (\(build))"
    }

    static func formattedVersion(shortVersion: String, buildNumber: String) -> String {
        let cleanVersion = shortVersion.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanBuild = buildNumber.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanVersion.isEmpty else { return "—" }
        return cleanBuild.isEmpty ? "v\(cleanVersion)" : "v\(cleanVersion) (\(cleanBuild))"
    }
}
