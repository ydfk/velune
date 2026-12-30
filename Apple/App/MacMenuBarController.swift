import SwiftUI

/// 与 Apple/Resources/Velune.icon/Assets/Ripples.svg 严格一致的双波纹矢量路径（视口 1024×1024）。
struct VeluneLogoMark: Shape {
    func path(in rect: CGRect) -> Path {
        var raw = Path()
        // 上波纹
        raw.move(to: CGPoint(x: 143, y: 502))
        raw.addCurve(to: CGPoint(x: 458, y: 309), control1: CGPoint(x: 282, y: 433), control2: CGPoint(x: 330, y: 309))
        raw.addCurve(to: CGPoint(x: 802, y: 466), control1: CGPoint(x: 588, y: 309), control2: CGPoint(x: 619, y: 438))
        raw.addCurve(to: CGPoint(x: 800, y: 476), control1: CGPoint(x: 821, y: 469), control2: CGPoint(x: 821, y: 477))
        raw.addCurve(to: CGPoint(x: 218, y: 548), control1: CGPoint(x: 588, y: 451), control2: CGPoint(x: 400, y: 575))
        raw.addCurve(to: CGPoint(x: 143, y: 502), control1: CGPoint(x: 159, y: 540), control2: CGPoint(x: 121, y: 519))
        raw.closeSubpath()

        // 下波纹
        raw.move(to: CGPoint(x: 258, y: 607))
        raw.addCurve(to: CGPoint(x: 823, y: 526), control1: CGPoint(x: 501, y: 607), control2: CGPoint(x: 626, y: 482))
        raw.addCurve(to: CGPoint(x: 866, y: 570), control1: CGPoint(x: 884, y: 540), control2: CGPoint(x: 902, y: 556))
        raw.addCurve(to: CGPoint(x: 585, y: 707), control1: CGPoint(x: 705, y: 623), control2: CGPoint(x: 737, y: 705))
        raw.addCurve(to: CGPoint(x: 257, y: 614), control1: CGPoint(x: 456, y: 710), control2: CGPoint(x: 405, y: 638))
        raw.addCurve(to: CGPoint(x: 258, y: 607), control1: CGPoint(x: 245, y: 612), control2: CGPoint(x: 246, y: 607))
        raw.closeSubpath()

        let bounds = raw.boundingRect
        guard bounds.width > 0, bounds.height > 0, rect.width > 0, rect.height > 0 else {
            return raw
        }
        let scale = min(rect.width / bounds.width, rect.height / bounds.height)
        let tx = rect.midX - bounds.midX * scale
        let ty = rect.midY - bounds.midY * scale
        let transform = CGAffineTransform(translationX: tx, y: ty).scaledBy(x: scale, y: scale)
        return raw.applying(transform)
    }
}

#if os(macOS)
import AppKit
import Observation

/// 使用与 App Logo 相同的 Ripples.svg 贝塞尔路径绘制 macOS 菜单栏模板图标（自动适配深浅外观与 Retina）。
enum VeluneMenuBarLogoRenderer {
    static func makeStatusBarImage() -> NSImage {
        let size = NSSize(width: 20, height: 18)
        let image = NSImage(size: size, flipped: true) { rect in
            let path = combinedRipplePath()
            let bounds = path.bounds
            guard bounds.width > 0, bounds.height > 0 else { return false }

            let drawWidth = rect.width - 2
            let drawHeight = rect.height - 4
            let scale = min(drawWidth / bounds.width, drawHeight / bounds.height)
            let tx = rect.midX - bounds.midX * scale
            let ty = rect.midY - bounds.midY * scale

            let transform = NSAffineTransform()
            transform.translateX(by: tx, yBy: ty)
            transform.scale(by: scale)
            path.transform(using: transform as AffineTransform)

            NSColor.black.setFill()
            path.fill()
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = "微澜"
        return image
    }

    private static func combinedRipplePath() -> NSBezierPath {
        let path = NSBezierPath()
        // 上波纹
        path.move(to: NSPoint(x: 143, y: 502))
        path.curve(to: NSPoint(x: 458, y: 309), controlPoint1: NSPoint(x: 282, y: 433), controlPoint2: NSPoint(x: 330, y: 309))
        path.curve(to: NSPoint(x: 802, y: 466), controlPoint1: NSPoint(x: 588, y: 309), controlPoint2: NSPoint(x: 619, y: 438))
        path.curve(to: NSPoint(x: 800, y: 476), controlPoint1: NSPoint(x: 821, y: 469), controlPoint2: NSPoint(x: 821, y: 477))
        path.curve(to: NSPoint(x: 218, y: 548), controlPoint1: NSPoint(x: 588, y: 451), controlPoint2: NSPoint(x: 400, y: 575))
        path.curve(to: NSPoint(x: 143, y: 502), controlPoint1: NSPoint(x: 159, y: 540), controlPoint2: NSPoint(x: 121, y: 519))
        path.close()

        // 下波纹
        path.move(to: NSPoint(x: 258, y: 607))
        path.curve(to: NSPoint(x: 823, y: 526), controlPoint1: NSPoint(x: 501, y: 607), controlPoint2: NSPoint(x: 626, y: 482))
        path.curve(to: NSPoint(x: 866, y: 570), controlPoint1: NSPoint(x: 884, y: 540), controlPoint2: NSPoint(x: 902, y: 556))
        path.curve(to: NSPoint(x: 585, y: 707), controlPoint1: NSPoint(x: 705, y: 623), controlPoint2: NSPoint(x: 737, y: 705))
        path.curve(to: NSPoint(x: 257, y: 614), controlPoint1: NSPoint(x: 456, y: 710), controlPoint2: NSPoint(x: 405, y: 638))
        path.curve(to: NSPoint(x: 258, y: 607), controlPoint1: NSPoint(x: 245, y: 612), controlPoint2: NSPoint(x: 246, y: 607))
        path.close()
        return path
    }
}

/// 负责 macOS 程序坞（Dock）显隐策略、窗口唤醒与菜单栏状态图标控制器托管。
@MainActor final class MacAppDelegate: NSObject, NSApplicationDelegate {
    private var model: VeluneAppModel?
    private var menuBarController: MacMenuBarController?
    private var openMainWindowAction: (() -> Void)?
    private var openSettingsAction: (() -> Void)?
    private var windowObservers: [NSObjectProtocol] = []
    private var isTerminating = false

    func configure(
        model: VeluneAppModel,
        openMainWindow: @escaping () -> Void,
        openSettings: @escaping () -> Void
    ) {
        self.model = model
        self.openMainWindowAction = openMainWindow
        self.openSettingsAction = openSettings

        if menuBarController == nil {
            menuBarController = MacMenuBarController(
                model: model,
                onOpenMainWindow: { [weak self] section in
                    self?.openMainWindow(section: section)
                },
                onOpenSettings: { [weak self] in
                    self?.openSettingsWindow()
                }
            )
            installWindowObservers()
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        openMainWindow()
        return false
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !isTerminating, let model else { return .terminateNow }
        guard model.tunnel.canDisconnect else { return .terminateNow }
        isTerminating = true
        Task { @MainActor [weak self] in
            await model.tunnel.disconnect()
            if model.macDriver.isSystemProxyActive && model.macDriver.issue == .restoreFailed {
                self?.isTerminating = false
                self?.openMainWindow(section: .overview)
                sender.reply(toApplicationShouldTerminate: false)
                return
            }
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    func openMainWindow(section: MainSection? = nil) {
        if let section, let model {
            model.mainSection = section
        }
        NSApp.setActivationPolicy(.regular)
        openMainWindowAction?()
        NSApp.activate()
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(50))
            let windows = Self.regularAppWindows()
            if let window = windows.first(where: { $0.identifier?.rawValue == "main" || $0.title == "微澜" }) ?? windows.first {
                if window.isMiniaturized { window.deminiaturize(nil) }
                window.makeKeyAndOrderFront(nil)
            }
            NSApp.activate()
        }
    }

    func openSettingsWindow() {
        NSApp.setActivationPolicy(.regular)
        openSettingsAction?()
        NSApp.activate()
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(50))
            NSApp.activate()
        }
    }

    private func installWindowObservers() {
        guard windowObservers.isEmpty else { return }
        let center = NotificationCenter.default
        let closeObserver = center.addObserver(forName: NSWindow.willCloseNotification, object: nil, queue: .main) { [weak self] notification in
            guard let closingWindow = notification.object as? NSWindow,
                  Self.isRegularAppWindow(closingWindow) else { return }
            Task { @MainActor [weak self] in
                // 延后到下一个主循环周期，等 AppKit 完成窗口关闭后再判断剩余常规窗口数量。
                await Task.yield()
                self?.syncDockVisibility(excluding: closingWindow)
            }
        }
        let keyObserver = center.addObserver(forName: NSWindow.didBecomeKeyNotification, object: nil, queue: .main) { [weak self] notification in
            guard let window = notification.object as? NSWindow,
                  Self.isRegularAppWindow(window) else { return }
            Task { @MainActor [weak self] in
                guard self != nil else { return }
                if NSApp.activationPolicy() != .regular {
                    NSApp.setActivationPolicy(.regular)
                }
            }
        }
        windowObservers = [closeObserver, keyObserver]
    }

    private func syncDockVisibility(excluding closingWindow: NSWindow?) {
        let remaining = Self.regularAppWindows().filter { window in
            if let closingWindow, window === closingWindow { return false }
            return window.isVisible || window.isMiniaturized
        }
        if remaining.isEmpty && NSApp.activationPolicy() != .accessory {
            NSApp.setActivationPolicy(.accessory)
        }
    }

    private static func isRegularAppWindow(_ window: NSWindow) -> Bool {
        window.styleMask.contains(.titled) && window.canBecomeMain && !(window is NSPanel)
    }

    private static func regularAppWindows() -> [NSWindow] {
        NSApp.windows.filter(isRegularAppWindow)
    }
}

/// 顶部菜单栏状态图标控制器：
/// - 左键单击：直接打开并聚焦主界面
/// - 右键单击（或 Ctrl + 左键）：弹出原生快捷菜单，可在代理核心不退出的前提下独立开关系统代理与 TUN 模式
@MainActor final class MacMenuBarController: NSObject, NSMenuDelegate {
    private let model: VeluneAppModel
    private let onOpenMainWindow: (MainSection?) -> Void
    private let onOpenSettings: () -> Void
    private let statusItem: NSStatusItem
    private var isActive = true
    private var refreshScheduled = false

    init(
        model: VeluneAppModel,
        onOpenMainWindow: @escaping (MainSection?) -> Void,
        onOpenSettings: @escaping () -> Void
    ) {
        self.model = model
        self.onOpenMainWindow = onOpenMainWindow
        self.onOpenSettings = onOpenSettings
        self.statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        super.init()

        if let button = statusItem.button {
            button.image = VeluneMenuBarLogoRenderer.makeStatusBarImage()
            button.imagePosition = .imageLeading
            button.target = self
            button.action = #selector(handleStatusBarClick(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
            button.setAccessibilityLabel("微澜")
        }

        observeAndRefresh()
    }

    deinit {
        isActive = false
    }

    // MARK: - 观察与刷新

    private func observeAndRefresh() {
        guard isActive else { return }
        refreshScheduled = false
        withObservationTracking {
            let phase = model.tunnel.phase
            let isConnected = phase == .connected
            let showSpeed = model.appPreferences.showMenuBarSpeed
            let downRate = model.trafficMonitor.currentDownRate
            let upRate = model.trafficMonitor.currentUpRate
            let summary = model.macDriver.accessSummaryForDisplay
            let statusTitle = Self.statusLabel(phase: phase, summary: summary)

            if let button = statusItem.button {
                button.appearsDisabled = !isConnected
                button.toolTip = "微澜 · \(statusTitle)"
                if showSpeed && isConnected {
                    let speedText = " ↓\(Self.compactRate(downRate)) ↑\(Self.compactRate(upRate))"
                    let attributes: [NSAttributedString.Key: Any] = [
                        .font: NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .medium)
                    ]
                    button.attributedTitle = NSAttributedString(string: speedText, attributes: attributes)
                } else if !button.title.isEmpty {
                    button.attributedTitle = NSAttributedString(string: "")
                }
            }
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.isActive, !self.refreshScheduled else { return }
                self.refreshScheduled = true
                self.observeAndRefresh()
            }
        }
    }

    // MARK: - 点击事件

    @objc private func handleStatusBarClick(_ sender: NSStatusBarButton) {
        let event = NSApp.currentEvent
        let isRightClick = event?.type == .rightMouseUp || (event?.modifierFlags.contains(.control) == true)
        if isRightClick {
            presentContextMenu(from: sender)
        } else {
            onOpenMainWindow(nil)
        }
    }

    private func presentContextMenu(from button: NSStatusBarButton) {
        let menu = buildContextMenu()
        menu.delegate = self
        statusItem.menu = menu
        button.performClick(nil)
    }

    func menuDidClose(_ menu: NSMenu) {
        // 必须清空 statusItem.menu，否则下次左键单击会被 AppKit 拦截成弹出菜单。
        statusItem.menu = nil
    }

    // MARK: - 右键快捷菜单构建

    private func buildContextMenu() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false

        let statusTitle = Self.statusLabel(phase: model.tunnel.phase, summary: model.macDriver.accessSummaryForDisplay)
        let headerItem = NSMenuItem(title: "微澜 \(AppVersionInfo.shortLabel) · \(statusTitle)", action: nil, keyEquivalent: "")
        headerItem.isEnabled = false
        menu.addItem(headerItem)

        if model.tunnel.phase == .connected, let port = model.macDriver.activeMixedPort, port > 0 {
            let portItem = NSMenuItem(title: "本地端口 127.0.0.1:\(port)", action: nil, keyEquivalent: "")
            portItem.isEnabled = false
            menu.addItem(portItem)
        }
        menu.addItem(.separator())

        // 独立接入开关：运行中直接热切换，不退出代理核心。
        let sysActive = model.macDriver.isCoreRunning ? model.macDriver.isSystemProxyActive : model.macDriver.systemProxyEnabled
        let sysItem = makeActionItem(
            title: "系统代理",
            state: sysActive ? .on : .off,
            enabled: !model.macDriver.isTogglingAccessMode
        ) { [weak self] in
            guard let self else { return }
            Task { @MainActor in
                await self.model.setMacSystemProxyEnabled(!sysActive)
            }
        }
        menu.addItem(sysItem)

        if MacProxyDriver.isTunDaemonEmbedded {
            let tunActive = model.macDriver.isCoreRunning ? model.macDriver.isTunActive : model.macDriver.tunEnabled
            let tunItem = makeActionItem(
                title: "TUN 模式",
                state: tunActive ? .on : .off,
                enabled: !model.macDriver.isTogglingAccessMode
            ) { [weak self] in
                guard let self else { return }
                Task { @MainActor in
                    await self.model.setMacTunEnabled(!tunActive)
                    if !tunActive && self.model.systemIntegration.tunDaemonStatus != .enabled {
                        self.onOpenMainWindow(.overview)
                    }
                }
            }
            menu.addItem(tunItem)
        }

        let primaryTitle: String
        switch model.tunnel.phase {
        case .preparing, .starting, .connecting, .verifying: primaryTitle = "取消启动"
        default: primaryTitle = model.tunnel.canDisconnect ? "停止代理" : "启动代理"
        }
        let primaryItem = makeActionItem(title: primaryTitle, enabled: model.canToggleTunnel) { [weak self] in
            guard let self else { return }
            self.model.changeTunnel(enabled: !self.model.tunnel.canDisconnect)
        }
        menu.addItem(primaryItem)

        if let failureMessage = model.tunnelFailureMessage {
            let issueItem = makeActionItem(title: failureMessage, enabled: true) { [weak self] in
                self?.onOpenMainWindow(.overview)
            }
            menu.addItem(issueItem)
        }

        menu.addItem(.separator())

        // 分流模式与节点
        if model.tunnel.confirmedSession != nil {
            let modeSubmenu = NSMenu()
            for mode in ProxyMode.allCases {
                let item = makeActionItem(
                    title: mode.title,
                    state: model.nodes.mode == mode ? .on : .off,
                    enabled: !model.nodes.mutating
                ) { [weak self] in
                    guard let self else { return }
                    Task { @MainActor in
                        self.model.nodes.bind(self.model.tunnel.confirmedSession)
                        await self.model.nodes.setMode(mode)
                        if let failure = self.model.nodes.failure {
                            self.model.errorMessage = failure
                            self.onOpenMainWindow(.nodes)
                        }
                    }
                }
                modeSubmenu.addItem(item)
            }
            let modeRoot = NSMenuItem(title: "分流模式", action: nil, keyEquivalent: "")
            modeRoot.submenu = modeSubmenu
            menu.addItem(modeRoot)
        }

        menu.addItem(makeActionItem(title: "选择节点") { [weak self] in
            self?.onOpenMainWindow(.nodes)
        })

        menu.addItem(.separator())

        // 配置切换
        if !model.profiles.isEmpty {
            let profileSubmenu = NSMenu()
            for profile in model.profiles {
                let item = makeActionItem(
                    title: profile.name,
                    state: model.selectedID == profile.id ? .on : .off,
                    enabled: !model.isBusy
                ) { [weak self] in
                    guard let self else { return }
                    Task { @MainActor in
                        await self.model.select(profile.id)
                    }
                }
                profileSubmenu.addItem(item)
            }
            let profileRoot = NSMenuItem(title: "配置", action: nil, keyEquivalent: "")
            profileRoot.submenu = profileSubmenu
            menu.addItem(profileRoot)
        }

        menu.addItem(makeActionItem(title: "导入配置…") { [weak self] in
            self?.onOpenMainWindow(.profiles)
            self?.model.presentImport()
        })

        menu.addItem(.separator())

        let loginEnabled = model.systemIntegration.launchAtLoginEnabled
        menu.addItem(makeActionItem(
            title: "开机自动启动",
            state: loginEnabled ? .on : .off
        ) { [weak self] in
            self?.model.systemIntegration.setLaunchAtLogin(!loginEnabled)
        })
        menu.addItem(makeActionItem(title: "打开微澜") { [weak self] in
            self?.onOpenMainWindow(.overview)
        })
        menu.addItem(makeActionItem(title: "核心设置") { [weak self] in
            self?.onOpenMainWindow(.coreSettings)
        })
        menu.addItem(makeActionItem(title: "检查更新…", enabled: model.updater.canCheckForUpdates) { [weak self] in
            self?.model.updater.checkForUpdates()
        })
        menu.addItem(makeActionItem(title: "设置…", keyEquivalent: ",") { [weak self] in
            self?.onOpenSettings()
        })

        menu.addItem(.separator())
        menu.addItem(makeActionItem(title: "退出微澜", keyEquivalent: "q") {
            NSApp.terminate(nil)
        })
        return menu
    }

    private func makeActionItem(
        title: String,
        state: NSControl.StateValue = .off,
        enabled: Bool = true,
        keyEquivalent: String = "",
        handler: @escaping @MainActor () -> Void
    ) -> NSMenuItem {
        let item = CallbackMenuItem(title: title, keyEquivalent: keyEquivalent, handler: handler)
        item.state = state
        item.isEnabled = enabled
        return item
    }

    private static func statusLabel(phase: ConnectionPhase, summary: String) -> String {
        switch phase {
        case .connected: return "运行中（\(summary)）"
        case .preparing, .starting, .connecting, .verifying: return "正在启动…"
        case .disconnecting: return "正在停止…"
        case .failed: return "连接未完成"
        default: return "未启动"
        }
    }

    private static func compactRate(_ bytesPerSecond: Int64) -> String {
        if bytesPerSecond >= 1_048_576 {
            return String(format: "%.1fM", Double(bytesPerSecond) / 1_048_576.0)
        } else if bytesPerSecond >= 1024 {
            return String(format: "%.0fK", Double(bytesPerSecond) / 1024.0)
        }
        return "\(max(0, bytesPerSecond))B"
    }
}

@MainActor private final class CallbackMenuItem: NSMenuItem {
    private let handler: @MainActor () -> Void

    init(title: String, keyEquivalent: String, handler: @escaping @MainActor () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(invoke), keyEquivalent: keyEquivalent)
        target = self
    }

    @available(*, unavailable)
    required init(coder: NSCoder) {
        fatalError("不支持从 coder 初始化 CallbackMenuItem")
    }

    @objc private func invoke() {
        handler()
    }
}
#endif
