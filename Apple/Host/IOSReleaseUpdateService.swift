#if os(iOS)
import Foundation
import Observation

/// 私有构建固定使用签名包内的清单，断网或配置错误时不切换到公开源。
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

    let usesBundledFeed: Bool
    #if DEBUG
    let isTestBuild = true
    #else
    let isTestBuild = false
    #endif
    private let defaults: UserDefaults
    private let lastCheckKey: String
    private let dismissedTagKey: String
    private static let otaManifestURLKey = "velune.ios.update.public.otaManifestURL"
    private static let throttleInterval: TimeInterval = 15 * 60
    private static let releasesEndpoint = URL(string: "https://api.github.com/repos/ydfk/velune/releases?per_page=50")!

    private(set) var phase: Phase = .idle
    private(set) var availableRelease: GitHubReleaseSummary?
    private(set) var availableOTAUpdate: IOSOTAUpdateCandidate?
    private(set) var lastCheckedAt: Date?
    private(set) var dismissedTag: String?
    private(set) var otaManifestURLString: String

    @ObservationIgnored private var activeTask: Task<Void, Never>?
    @ObservationIgnored private var hasCompletedCheckInSession = false

    init(defaults: UserDefaults = .standard, bundle: Bundle = .main) {
        let rawEmbedded = (bundle.object(forInfoDictionaryKey: "VeluneOTAManifestURL") as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let embedded = (rawEmbedded?.isEmpty == false) ? rawEmbedded : nil
        let prefix = embedded == nil ? "velune.ios.update.public" : "velune.ios.update.private"
        let checkKey = prefix + ".lastCheck"
        let dismissKey = prefix + ".dismissedTag"
        self.defaults = defaults
        self.lastCheckKey = checkKey
        self.dismissedTagKey = dismissKey
        self.usesBundledFeed = embedded != nil
        self.otaManifestURLString = embedded ?? defaults.string(forKey: Self.otaManifestURLKey) ?? ""
        self.dismissedTag = defaults.string(forKey: dismissKey)
        if let ts = defaults.object(forKey: checkKey) as? TimeInterval, ts > 0 {
            self.lastCheckedAt = Date(timeIntervalSince1970: ts)
        }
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
        defaults.set(key, forKey: dismissedTagKey)
    }

    /// 保存或清空私有 OTA `manifest.plist` HTTPS 地址；返回错误信息（nil 表示成功）。
    @discardableResult
    func updateOTAManifestURL(_ raw: String) -> String? {
        guard !usesBundledFeed else { return "私有版使用随应用提供的更新源。" }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty, (try? IOSOTAManifestParser.parseManifestURL(trimmed)) == nil {
            return "请输入有效的 HTTPS manifest.plist 地址。"
        }
        guard trimmed != otaManifestURLString else { return nil }
        activeTask?.cancel()
        activeTask = nil
        otaManifestURLString = trimmed
        availableOTAUpdate = nil
        availableRelease = nil
        lastCheckedAt = nil
        dismissedTag = nil
        phase = .idle
        defaults.removeObject(forKey: lastCheckKey)
        defaults.removeObject(forKey: dismissedTagKey)
        defaults.set(trimmed.isEmpty ? nil : trimmed, forKey: Self.otaManifestURLKey)
        return nil
    }

    func checkIfDue() {
        if hasCompletedCheckInSession, let lastCheckedAt, Date().timeIntervalSince(lastCheckedAt) < Self.throttleInterval {
            return
        }
        startCheck(silentOnError: true)
    }

    func checkNow() {
        dismissedTag = nil
        defaults.removeObject(forKey: dismissedTagKey)
        startCheck(silentOnError: false)
    }

    private func startCheck(silentOnError: Bool) {
        guard !isTestBuild, activeTask == nil else { return }
        phase = .checking
        let currentVersion = AppVersionInfo.shortVersion()
        let currentBuild = AppVersionInfo.buildNumber()
        let configuredOTAURL = try? IOSOTAManifestParser.parseManifestURL(otaManifestURLString)

        if usesBundledFeed && configuredOTAURL == nil {
            phase = .failed("私有更新源配置无效。")
            return
        }
        activeTask = Task { [weak self] in
            defer { if !Task.isCancelled { self?.activeTask = nil } }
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
            let (data, response) = try await URLSession.shared.data(for: request, delegate: OTARequestDelegate())
            guard !Task.isCancelled, response.url == manifestURL, data.count <= 1_048_576 else {
                throw URLError(.badServerResponse)
            }
            guard let http = response as? HTTPURLResponse else {
                throw URLError(.badServerResponse)
            }
            guard http.statusCode == 200 else {
                throw NSError(domain: "dev.velune.updater", code: http.statusCode)
            }
            let manifest = try IOSOTAManifestParser.parse(data)
            if usesBundledFeed && !IOSOTAManifestParser.matchesPrivateFeed(manifest, at: manifestURL) {
                throw IOSOTAManifestError.invalidFormat
            }
            let installURL = try IOSOTAManifestParser.installURL(forManifestURL: manifestURL)
            let candidate = IOSOTAUpdateCandidate(manifest: manifest, manifestURL: manifestURL, installURL: installURL)
            let now = Date()
            defaults.set(now.timeIntervalSince1970, forKey: lastCheckKey)
            self.lastCheckedAt = now
            self.hasCompletedCheckInSession = true
            self.availableRelease = nil
            if IOSOTAManifestParser.isNewer(manifest, currentVersion: currentVersion, currentBuild: currentBuild) {
                self.availableOTAUpdate = candidate
                self.phase = .otaUpdateAvailable(candidate)
            } else {
                self.availableOTAUpdate = nil
                if manifest.version == currentVersion, let build = manifest.buildNumber, build == Int(currentBuild) {
                    self.phase = .otaUpToDate(candidate)
                } else {
                    self.phase = .upToDate
                }
            }
        } catch let error as IOSOTAManifestError {
            guard !Task.isCancelled else { return }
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
            guard !Task.isCancelled else { return }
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
        request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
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
            guard !Task.isCancelled else { return }
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let releases = try decoder.decode([GitHubReleaseSummary].self, from: data)
            let evaluation = ReleaseUpdateEvaluator.latestIOSRelease(from: releases, currentVersion: currentVersion)
            let now = Date()
            defaults.set(now.timeIntervalSince1970, forKey: lastCheckKey)
            self.lastCheckedAt = now
            self.hasCompletedCheckInSession = true
            self.availableOTAUpdate = nil
            if evaluation.hasUpdate, let latest = evaluation.latest {
                self.availableRelease = latest
                self.phase = .updateAvailable(latest)
            } else {
                self.availableRelease = nil
                self.phase = .upToDate
            }
        } catch {
            guard !Task.isCancelled else { return }
            if silentOnError {
                self.phase = .idle
            } else {
                self.phase = .failed("暂时无法检查更新，请稍后重试。")
            }
        }
    }
}

private final class OTARequestDelegate: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
#endif
