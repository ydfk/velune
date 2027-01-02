import SwiftUI
import NetworkExtension
import CloudKit

@main struct VeluneApp: App {
    @State private var model: VeluneAppModel
    #if os(macOS)
    @NSApplicationDelegateAdaptor(MacAppDelegate.self) private var appDelegate
    #endif

    init() {
        let model = VeluneAppModel()
        _model = State(initialValue: model)
        #if os(iOS)
        VeluneWidgetIntentBridge.shared.register { action in
            await model.performWidgetTunnelAction(action)
        }
        #endif
    }

    var body: some Scene {
        #if os(macOS)
        Window("微澜", id: "main") {
            rootView
                .frame(minWidth: 980, minHeight: 620)
                .preferredColorScheme(preferredColorScheme)
                .background(MacWindowBridge(model: model, appDelegate: appDelegate))
        }
        .defaultSize(width: 1280, height: 780)
        Settings {
            NavigationStack { VeluneSettingsView(model: model) }
                .frame(minWidth: 520, minHeight: 480)
                .preferredColorScheme(preferredColorScheme)
                .background(MacWindowBridge(model: model, appDelegate: appDelegate))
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

    #if os(macOS)
    private var preferredColorScheme: ColorScheme? {
        switch model.appPreferences.appearance {
        case .system: return nil
        case .light: return .light
        case .dark: return .dark
        }
    }
    #endif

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
/// 将 SwiftUI 的 openWindow / openSettings 环境动作注入到 AppKit 菜单栏与 Dock 控制器中。
private struct MacWindowBridge: View {
    let model: VeluneAppModel
    let appDelegate: MacAppDelegate
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .onAppear {
                appDelegate.configure(
                    model: model,
                    openMainWindow: { openWindow(id: "main") },
                    openSettings: { openSettings() }
                )
            }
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
