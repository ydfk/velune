import SwiftUI
import NetworkExtension
import CloudKit

@main struct VeluneApp: App {
    @State private var model = VeluneAppModel()

    var body: some Scene {
        #if os(macOS)
        Window("微澜", id: "main") { rootView.frame(minWidth: 860, minHeight: 580) }.defaultSize(width: 1100, height: 740)
        MenuBarExtra {
            VeluneQuickMenu(model: model)
        } label: {
            VeluneMenuBarIcon(tunnel: model.tunnel)
        }
        Settings {
            NavigationStack { VeluneSettingsView(model: model) }
                .frame(minWidth: 460, minHeight: 420)
                .task {
                    await model.load()
                    while !Task.isCancelled {
                        await model.sync.refresh()
                        do { try await Task.sleep(for: .seconds(10)) } catch { return }
                    }
                }
                .onReceive(NotificationCenter.default.publisher(for: .CKAccountChanged)) { _ in
                    Task { await model.syncAccountChanged() }
                }
        }
        #else
        WindowGroup {
            rootView
                .onOpenURL { url in
                    Task { await model.handleDeepLink(url) }
                }
        }
        #endif
    }

    private var rootView: some View {
        VeluneRootView(model: model)
            .tint(Color("VeluneAccent"))
            #if DEBUG && targetEnvironment(simulator)
            .preferredColorScheme(UUID(uuidString: ProcessInfo.processInfo.environment["VELUNE_UI_TEST_ROOT"] ?? "") != nil
                && ProcessInfo.processInfo.environment["VELUNE_UI_TEST_DARK"] == "1" ? .dark : nil)
            #endif
            .task { await model.load() }
            .onReceive(NotificationCenter.default.publisher(for: .CKAccountChanged)) { _ in
                Task { await model.syncAccountChanged() }
            }
            .onReceive(NotificationCenter.default.publisher(for: .NEVPNStatusDidChange)) { _ in
                Task { await model.tunnel.refresh() }
            }
            .onReceive(NotificationCenter.default.publisher(for: .NEVPNConfigurationChange)) { _ in
                Task { await model.vpnConfigurationChanged() }
            }
    }
}

#if os(macOS)
/// 独立的菜单栏图标视图：将对 tunnel.phase 的观察隔离在子视图内，避免触发整个 AppGraph / MainMenu 反复重算。
private struct VeluneMenuBarIcon: View {
    let tunnel: TunnelController

    var body: some View {
        Image(systemName: tunnel.phase == .connected ? "dot.radiowaves.left.and.right" : "water.waves")
            .accessibilityLabel("微澜")
    }
}

private struct VeluneQuickMenu: View {
    @Bindable var model: VeluneAppModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        // 第一组：状态、接入方式、连接开关与就地错误
        Text(statusLabel)
        MacAccessPicker(model: model)
        Button(primaryActionTitle) {
            if model.tunnel.canDisconnect {
                model.changeTunnel(enabled: false)
            } else {
                model.changeTunnel(enabled: true)
            }
        }
        .disabled(!model.canToggleTunnel)
        if let message = model.tunnelFailureMessage {
            Button(message) { show(.overview) }
        }
        Divider()

        // 第二组：分流模式、当前节点与收藏节点
        if model.tunnel.confirmedSession != nil {
            Menu("分流模式") {
                ForEach(ProxyMode.allCases, id: \.self) { mode in
                    Button {
                        Task {
                            model.nodes.bind(model.tunnel.confirmedSession)
                            await model.nodes.setMode(mode)
                            if let failure = model.nodes.failure { model.errorMessage = failure; show(.nodes) }
                        }
                    } label: {
                        if model.nodes.mode == mode { Label(mode.title, systemImage: "checkmark") }
                        else { Text(mode.title) }
                    }
                }
            }.disabled(model.nodes.mutating)
        }
        if let session = model.tunnel.confirmedSession, session == model.nodes.session,
           let profileID = session.identity?.profileID, model.nodeCollection.profileID == profileID,
           let favorites = model.nodeCollection.snapshot?.favorites, !favorites.isEmpty {
            Menu("收藏节点") {
                ForEach(favorites) { favorite in
                    Button("\(favorite.node) · \(favorite.group)") {
                        Task {
                            guard session == model.nodes.session else { return }
                            do { _ = try await model.nodes.select(group: favorite.group, node: favorite.node) }
                            catch {
                                model.errorMessage = "未能切换收藏节点，请在策略组内确认节点是否可用。"
                                show(.nodes)
                            }
                        }
                    }
                }
            }.disabled(model.nodes.mutating || model.nodes.mode == .direct)
        }
        Button("选择节点") { show(.nodes) }
        Divider()

        // 第三组：配置、打开窗口、设置与退出
        if !model.profiles.isEmpty {
            Menu(model.tunnel.canDisconnect ? "下次连接使用" : "配置") {
                ForEach(model.profiles) { profile in
                    Button { Task { await model.select(profile.id) } } label: {
                        if model.selectedID == profile.id { Label(profile.name, systemImage: "checkmark") }
                        else { Text(profile.name) }
                    }
                }
            }.disabled(model.isBusy)
        }
        Button("导入配置…") { show(.profiles); model.presentImport() }
        Toggle("开机自动启动", isOn: Binding(
            get: { model.systemIntegration.launchAtLoginEnabled },
            set: { model.systemIntegration.setLaunchAtLogin($0) }
        ))
        Button("打开微澜") { show(.overview) }
        SettingsLink { Text("设置…") }
        Button("退出微澜") {
            Task {
                if model.macDriver.mode == .system && model.tunnel.canDisconnect {
                    await model.tunnel.disconnect()
                    if model.macDriver.issue == .restoreFailed { show(.overview); return }
                }
                NSApp.terminate(nil)
            }
        }
    }

    private var statusLabel: String {
        switch model.tunnel.phase {
        case .connected: return model.macDriver.mode == .system ? "系统代理已开启" : "TUN 已连接"
        case .preparing, .starting, .connecting, .verifying: return "正在连接…"
        case .disconnecting: return "正在断开…"
        case .failed: return "连接未完成"
        default: return "未连接"
        }
    }

    private var primaryActionTitle: String {
        switch model.tunnel.phase {
        case .preparing, .starting, .connecting, .verifying: return "取消连接"
        default: return model.tunnel.canDisconnect ? "断开连接" : "连接"
        }
    }

    private func show(_ section: MainSection) {
        model.mainSection = section
        openWindow(id: "main")
        NSApp.activate()
    }
}
#endif

extension Date {
    // 使用系统区域、日历和时区。中国大陆采用年月日顺序，时钟保留用户的小时制偏好。
    private var displayStyle: Date.FormatStyle {
        let locale = Locale.autoupdatingCurrent
        return Date.FormatStyle(locale: locale.region?.identifier == "CN" ? Locale(identifier: "zh_CN") : locale,
                                calendar: .autoupdatingCurrent, timeZone: .autoupdatingCurrent)
    }
    var displayDate: String { formatted(displayStyle.year().month().day()) }
    var displayDateTime: String { formatted(displayStyle.year().month().day().hour().minute()) }
    var displayClock: String { formatted(displayStyle.hour().minute().second()) }
}
