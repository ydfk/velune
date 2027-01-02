#if os(macOS)
import AppKit
import Foundation
import Observation
#if canImport(Sparkle)
import Sparkle
#endif

/// macOS 自动更新服务：基于 Sparkle 2 与 Ed25519 签名验证，发布包配置公钥后自动启用。
@MainActor @Observable final class MacUpdaterService {
    private static let automaticChecksKey = "velune.mac.automaticallyChecksForUpdates"

    let isConfigured: Bool
    private let isPrivate: Bool
    let canCheckForUpdates: Bool
    var automaticallyChecksForUpdates: Bool

    #if canImport(Sparkle)
    @ObservationIgnored private let updaterController: SPUStandardUpdaterController?
    #endif

    init(bundle: Bundle = .main, defaults: UserDefaults = .standard) {
        let publicKey = (bundle.object(forInfoDictionaryKey: "SUPublicEDKey") as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let feed = bundle.object(forInfoDictionaryKey: "SUFeedURL") as? String
        self.isPrivate = bundle.object(forInfoDictionaryKey: "VelunePrivateUpdates") as? Bool == true
        #if DEBUG
        let configured = false
        #else
        let configured = feed?.hasPrefix("https://") == true && !publicKey.isEmpty
            && !publicKey.hasPrefix("REPLACE_")
            && !publicKey.hasPrefix("$(")
        #endif
        self.isConfigured = configured
        self.canCheckForUpdates = configured

        let initialAutomaticChecks: Bool
        if defaults.object(forKey: Self.automaticChecksKey) != nil {
            initialAutomaticChecks = defaults.bool(forKey: Self.automaticChecksKey)
        } else {
            initialAutomaticChecks = true
        }
        self.automaticallyChecksForUpdates = initialAutomaticChecks

        #if canImport(Sparkle) && !DEBUG
        if configured {
            let controller = SPUStandardUpdaterController(
                startingUpdater: true,
                updaterDelegate: nil,
                userDriverDelegate: nil
            )
            controller.updater.automaticallyChecksForUpdates = initialAutomaticChecks
            self.updaterController = controller
        } else {
            self.updaterController = nil
        }
        #elseif canImport(Sparkle)
        self.updaterController = nil
        #endif
    }

    var statusHint: String {
        if isConfigured {
            if isPrivate { return "通过私有更新站检查更新并校验 Ed25519 签名。" }
            return "通过 GitHub Releases 自动检查并校验 Ed25519 签名。"
        }
        return "当前构建已停用更新检查。"
    }

    func setAutomaticChecks(_ enabled: Bool) {
        automaticallyChecksForUpdates = enabled
        UserDefaults.standard.set(enabled, forKey: Self.automaticChecksKey)
        #if canImport(Sparkle)
        updaterController?.updater.automaticallyChecksForUpdates = enabled
        #endif
    }

    func checkForUpdates() {
        #if canImport(Sparkle)
        guard isConfigured, let updaterController else { return }
        NSApp.activate(ignoringOtherApps: true)
        updaterController.checkForUpdates(nil)
        #endif
    }
}
#endif
