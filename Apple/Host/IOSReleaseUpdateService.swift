#if os(iOS)
import Foundation
import Observation

/// iOS 新版本检查服务：
/// - 若已配置私有 HTTPS OTA `manifest.plist` 地址，优先解析 Apple OTA 清单并支持 `itms-services://` 一键无线覆盖安装。
/// - 未配置 OTA 地址时回退查询 GitHub Releases 中的 `ios-v*` 正式标签，隔离 `macos-v*` 与 `macos-appcast`。
@MainActor @Observable final class IOSReleaseUpdateService {
    enum Phase: Equatable {
        case idle
        case checking
        case upToDate
        case updateAvailable(GitHubReleaseSummary)
        case otaUpdateAvailable(IOSOTAUpdateCandidate)
        case otaUpToDate(IOSOTAUpdateCandidate)
        case failed(String)
    }

    private static let lastCheckKey = "velune.ios.update.lastCheck"
    private static let dismissedTagKey = "velune.ios.update.dismissedTag"
    private static let otaManifestURLKey = "velune.ios.update.otaManifestURL"
    private static let throttleInterval: TimeInterval = 6 * 3600
    private static let releasesEndpoint = URL(string: "https://api.github.com/repos/ydfk/velune/releases?per_page=20")!

    private(set) var phase: Phase = .idle
    private(set) var availableRelease: GitHubReleaseSummary?
    private(set) var availableOTAUpdate: IOSOTAUpdateCandidate?
    private(set) var lastCheckedAt: Date?
    private(set) var dismissedTag: String?
    private(set) var otaManifestURLString: String

    @ObservationIgnored private var activeTask: Task<Void, Never>?

    init(defaults: UserDefaults = .standard) {
        if let ts = defaults.object(forKey: Self.lastCheckKey) as? TimeInterval, ts > 0 {
            self.lastCheckedAt = Date(timeIntervalSince1970: ts)
        }
        self.dismissedTag = defaults.string(forKey: Self.dismissedTagKey)
        self.otaManifestURLString = defaults.string(forKey: Self.otaManifestURLKey) ?? ""
    }

    var isOTAConfigured: Bool {
        (try? IOSOTAManifestParser.parseManifestURL(otaManifestURLString)) != nil
    }

    var shouldShowOverviewBanner: Bool {
        if let availableOTAUpdate {
            return dismissedTag != availableOTAUpdate.identityKey
        }
        guard let availableRelease else { return false }
        return dismissedTag != availableRelease.tagName
    }

    func dismissBanner() {
        let key = availableOTAUpdate?.identityKey ?? availableRelease?.tagName
        guard let key else { return }
        dismissedTag = key
        UserDefaults.standard.set(key, forKey: Self.dismissedTagKey)
    }

    /// 保存或清空私有 OTA `manifest.plist` HTTPS 地址；返回错误信息（nil 表示成功）。
    @discardableResult
    func updateOTAManifestURL(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            otaManifestURLString = ""
            availableOTAUpdate = nil
            availableRelease = nil
            phase = .idle
            UserDefaults.standard.removeObject(forKey: Self.otaManifestURLKey)
            return nil
        }
        guard let validated = try? IOSOTAManifestParser.parseManifestURL(trimmed) else {
            return "请输入有效的 HTTPS manifest.plist 地址。"
        }
        otaManifestURLString = validated.absoluteString
        availableOTAUpdate = nil
        availableRelease = nil
        phase = .idle
        UserDefaults.standard.set(validated.absoluteString, forKey: Self.otaManifestURLKey)
        return nil
    }

    func checkIfDue() {
        if let lastCheckedAt, Date().timeIntervalSince(lastCheckedAt) < Self.throttleInterval {
            return
        }
        startCheck(silentOnError: true)
    }

    func checkNow() {
        startCheck(silentOnError: false)
    }

    private func startCheck(silentOnError: Bool) {
        guard activeTask == nil else { return }
        phase = .checking
        let currentVersion = AppVersionInfo.shortVersion()
        let currentBuild = AppVersionInfo.buildNumber()
        let configuredOTAURL = try? IOSOTAManifestParser.parseManifestURL(otaManifestURLString)

        activeTask = Task { [weak self] in
            defer { self?.activeTask = nil }
            if let manifestURL = configuredOTAURL {
                await self?.checkOTAManifest(
                    manifestURL,
                    currentVersion: currentVersion,
                    currentBuild: currentBuild,
                    silentOnError: silentOnError
                )
            } else {
                await self?.checkGitHubReleases(
                    currentVersion: currentVersion,
                    silentOnError: silentOnError
                )
            }
        }
    }

    private func checkOTAManifest(
        _ manifestURL: URL,
        currentVersion: String,
        currentBuild: String,
        silentOnError: Bool
    ) async {
        var request = URLRequest(url: manifestURL)
        request.timeoutInterval = 12
        request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        request.setValue("Velune-iOS/\(currentVersion)", forHTTPHeaderField: "User-Agent")
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                throw URLError(.badServerResponse)
            }
            guard http.statusCode == 200 else {
                throw NSError(domain: "dev.velune.updater", code: http.statusCode)
            }
            let manifest = try IOSOTAManifestParser.parse(data)
            let installURL = try IOSOTAManifestParser.installURL(forManifestURL: manifestURL)
            let candidate = IOSOTAUpdateCandidate(manifest: manifest, manifestURL: manifestURL, installURL: installURL)
            let now = Date()
            UserDefaults.standard.set(now.timeIntervalSince1970, forKey: Self.lastCheckKey)
            self.lastCheckedAt = now
            self.availableRelease = nil
            if IOSOTAManifestParser.isNewer(manifest, currentVersion: currentVersion, currentBuild: currentBuild) {
                self.availableOTAUpdate = candidate
                self.phase = .otaUpdateAvailable(candidate)
            } else {
                self.availableOTAUpdate = nil
                self.phase = .otaUpToDate(candidate)
            }
        } catch let error as IOSOTAManifestError {
            if silentOnError {
                self.phase = .idle
            } else {
                let message: String
                switch error {
                case .bundleIdentifierMismatch:
                    message = "OTA 清单 Bundle ID 与当前应用不一致。"
                case .insecurePackageURL:
                    message = "OTA 清单中的安装包地址必须使用 HTTPS。"
                default:
                    message = "OTA 清单格式无效，请检查 manifest.plist。"
                }
                self.phase = .failed(message)
            }
        } catch {
            if silentOnError {
                self.phase = .idle
            } else {
                self.phase = .failed("无法拉取 OTA 清单，请检查地址与网络状态。")
            }
        }
    }

    private func checkGitHubReleases(currentVersion: String, silentOnError: Bool) async {
        var request = URLRequest(url: Self.releasesEndpoint)
        request.timeoutInterval = 12
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("Velune-iOS/\(currentVersion)", forHTTPHeaderField: "User-Agent")
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                throw URLError(.badServerResponse)
            }
            guard http.statusCode == 200 else {
                throw NSError(domain: "dev.velune.updater", code: http.statusCode)
            }
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let releases = try decoder.decode([GitHubReleaseSummary].self, from: data)
            let evaluation = ReleaseUpdateEvaluator.latestIOSRelease(from: releases, currentVersion: currentVersion)
            let now = Date()
            UserDefaults.standard.set(now.timeIntervalSince1970, forKey: Self.lastCheckKey)
            self.lastCheckedAt = now
            self.availableOTAUpdate = nil
            if evaluation.hasUpdate, let latest = evaluation.latest {
                self.availableRelease = latest
                self.phase = .updateAvailable(latest)
            } else {
                self.availableRelease = nil
                self.phase = .upToDate
            }
        } catch {
            if silentOnError {
                self.phase = .idle
            } else {
                self.phase = .failed("暂时无法检查更新，请稍后重试。")
            }
        }
    }
}
#endif
