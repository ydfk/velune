#if os(iOS)
import Foundation
import Observation

/// iOS 新版本检查服务：查询 GitHub Releases 中的 `ios-v*` 正式标签，隔离 `macos-v*` 与 `macos-appcast`。
@MainActor @Observable final class IOSReleaseUpdateService {
    enum Phase: Equatable {
        case idle
        case checking
        case upToDate
        case updateAvailable(GitHubReleaseSummary)
        case failed(String)
    }

    private static let lastCheckKey = "velune.ios.update.lastCheck"
    private static let dismissedTagKey = "velune.ios.update.dismissedTag"
    private static let throttleInterval: TimeInterval = 6 * 3600
    private static let releasesEndpoint = URL(string: "https://api.github.com/repos/ydfk/velune/releases?per_page=20")!

    private(set) var phase: Phase = .idle
    private(set) var availableRelease: GitHubReleaseSummary?
    private(set) var lastCheckedAt: Date?
    private(set) var dismissedTag: String?

    @ObservationIgnored private var activeTask: Task<Void, Never>?

    init(defaults: UserDefaults = .standard) {
        if let ts = defaults.object(forKey: Self.lastCheckKey) as? TimeInterval, ts > 0 {
            self.lastCheckedAt = Date(timeIntervalSince1970: ts)
        }
        self.dismissedTag = defaults.string(forKey: Self.dismissedTagKey)
    }

    var shouldShowOverviewBanner: Bool {
        guard let availableRelease else { return false }
        return dismissedTag != availableRelease.tagName
    }

    func dismissBanner() {
        guard let tag = availableRelease?.tagName else { return }
        dismissedTag = tag
        UserDefaults.standard.set(tag, forKey: Self.dismissedTagKey)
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
        activeTask = Task { [weak self] in
            defer { self?.activeTask = nil }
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
                guard let self else { return }
                self.lastCheckedAt = now
                if evaluation.hasUpdate, let latest = evaluation.latest {
                    self.availableRelease = latest
                    self.phase = .updateAvailable(latest)
                } else {
                    self.availableRelease = nil
                    self.phase = .upToDate
                }
            } catch {
                guard let self else { return }
                if silentOnError {
                    self.phase = .idle
                } else {
                    self.phase = .failed("暂时无法检查更新，请稍后重试。")
                }
            }
        }
    }
}
#endif
