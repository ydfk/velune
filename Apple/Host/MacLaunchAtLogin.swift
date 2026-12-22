#if os(macOS)
import Foundation
import Observation
import ServiceManagement

/// 管理 macOS 开机自动启动（SMAppService.mainApp）与系统代理后台助手（SMAppService.agent）状态。
@MainActor @Observable final class MacSystemIntegration {
    private let mainAppService = SMAppService.mainApp
    private let proxyAgentService = SMAppService.agent(plistName: "dev.velune.proxy.plist")

    private(set) var launchAtLoginEnabled = false
    private(set) var launchAtLoginRequiresApproval = false
    private(set) var proxyAgentStatus: SMAppService.Status = .notRegistered
    private(set) var lastNotice: String?

    init() {
        refresh()
    }

    var proxyAgentStatusTitle: String {
        switch proxyAgentStatus {
        case .enabled: return "已启用"
        case .requiresApproval: return "等待系统批准"
        case .notRegistered: return "未注册"
        case .notFound: return "未找到（请从「应用程序」启动）"
        @unknown default: return "未知状态"
        }
    }

    func refresh() {
        let loginStatus = mainAppService.status
        let nextEnabled = loginStatus == .enabled || loginStatus == .requiresApproval
        let nextApproval = loginStatus == .requiresApproval
        let nextProxyStatus = proxyAgentService.status
        if launchAtLoginEnabled != nextEnabled { launchAtLoginEnabled = nextEnabled }
        if launchAtLoginRequiresApproval != nextApproval { launchAtLoginRequiresApproval = nextApproval }
        if proxyAgentStatus != nextProxyStatus { proxyAgentStatus = nextProxyStatus }
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        lastNotice = nil
        do {
            if enabled {
                try mainAppService.register()
            } else {
                try mainAppService.unregister()
            }
            refresh()
            if enabled && launchAtLoginRequiresApproval {
                lastNotice = "请在「系统设置 → 通用 → 登录项与扩展」中允许微澜开机启动。"
            }
        } catch {
            refresh()
            let ns = error as NSError
            lastNotice = "未能更新开机自动启动（\(ns.domain) \(ns.code)）。"
        }
    }

    func registerProxyAgent() async {
        lastNotice = nil
        do {
            if proxyAgentService.status != .enabled {
                try proxyAgentService.register()
            }
        } catch {
            try? await proxyAgentService.unregister()
            do {
                try proxyAgentService.register()
            } catch {
                let ns = error as NSError
                lastNotice = "注册代理助手失败（\(ns.domain) \(ns.code)）。请确认从「应用程序」启动新版微澜。"
            }
        }
        refresh()
        if proxyAgentStatus == .requiresApproval {
            lastNotice = "请在「系统设置 → 通用 → 登录项与扩展」允许微澜后台项目。"
        }
    }

    func openLoginItemsSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }
}
#endif
