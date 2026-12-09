import SwiftUI
import NetworkExtension
import CloudKit

@main struct VeluneApp: App {
    @State private var model = VeluneAppModel()

    var body: some Scene {
        #if os(macOS)
        WindowGroup { rootView.frame(minWidth: 720, minHeight: 520) }.defaultSize(width: 960, height: 680)
        Settings {
            NavigationStack { VeluneSettingsView(sync: model.sync) }
                .frame(minWidth: 460, minHeight: 420)
                .task {
                    await model.load()
                    while !Task.isCancelled {
                        await model.sync.refresh()
                        do { try await Task.sleep(for: .seconds(5)) } catch { return }
                    }
                }
                .onReceive(NotificationCenter.default.publisher(for: .CKAccountChanged)) { _ in
                    Task { await model.syncAccountChanged() }
                }
        }
        #else
        WindowGroup { rootView }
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
    }
}
