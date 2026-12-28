#if os(macOS)
import Foundation
import Observation
import ServiceManagement

/// 管理 macOS 开机自动启动（SMAppService.mainApp）、系统代理助手（SMAppService.agent）与 TUN 后台服务（SMAppService.daemon）状态。
@MainActor @Observable final class MacSystemIntegration {
    private let mainAppService = SMAppService.mainApp
    private let proxyAgentService = SMAppService.agent(plistName: "dev.velune.proxy.plist")
    private let tunDaemonService = SMAppService.daemon(plistName: TunIPC.plistName)

    private(set) var launchAtLoginEnabled = false
    private(set) var launchAtLoginRequiresApproval = false
    private(set) var proxyAgentStatus: SMAppService.Status = .notRegistered
    private(set) var tunDaemonStatus: SMAppService.Status = .notRegistered
    private(set) var lastNotice: String?

    init() {
        refresh()
    }

    var proxyAgentStatusTitle: String {
        Self.statusTitle(proxyAgentStatus)
    }

    var tunDaemonStatusTitle: String {
        Self.statusTitle(tunDaemonStatus)
    }

    private static func statusTitle(_ status: SMAppService.Status) -> String {
        switch status {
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
        let nextTunStatus = tunDaemonService.status
        if launchAtLoginEnabled != nextEnabled { launchAtLoginEnabled = nextEnabled }
        if launchAtLoginRequiresApproval != nextApproval { launchAtLoginRequiresApproval = nextApproval }
        if proxyAgentStatus != nextProxyStatus { proxyAgentStatus = nextProxyStatus }
        if tunDaemonStatus != nextTunStatus { tunDaemonStatus = nextTunStatus }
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

    func registerTunDaemon() async {
        lastNotice = nil
        do {
            if tunDaemonService.status != .enabled {
                try tunDaemonService.register()
            }
        } catch {
            try? await tunDaemonService.unregister()
            do {
                try tunDaemonService.register()
            } catch {
                let ns = error as NSError
                lastNotice = "注册 TUN 后台服务失败（\(ns.domain) \(ns.code)）。请确认从「应用程序」启动新版微澜。"
            }
        }
        refresh()
        if tunDaemonStatus == .requiresApproval {
            lastNotice = "请在「系统设置 → 通用 → 登录项与扩展」允许微澜后台服务。"
        }
    }

    func openLoginItemsSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }
}
#endif
