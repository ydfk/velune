import SwiftUI
import NetworkExtension

@main struct VeluneApp: App {
    @State private var model = VeluneAppModel()

    var body: some Scene {
        #if os(macOS)
        WindowGroup { rootView.frame(minWidth: 720, minHeight: 520) }.defaultSize(width: 960, height: 680)
        Settings { VeluneSettingsView().frame(width: 460, height: 360) }
        #else
        WindowGroup { rootView }
        #endif
    }

    private var rootView: some View {
        VeluneRootView(model: model)
            .tint(Color("VeluneAccent"))
            .task { await model.load() }
            .onReceive(NotificationCenter.default.publisher(for: .NEVPNStatusDidChange)) { _ in
                Task { await model.tunnel.refresh() }
            }
    }
}
