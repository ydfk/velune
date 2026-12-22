import SwiftUI

enum MainSection: String, CaseIterable, Identifiable {
    case overview = "概览", nodes = "代理", profiles = "配置", connections = "连接", rules = "规则", logs = "日志", settings = "设置"
    var id: Self { self }
    var symbol: String {
        switch self { case .overview: "water.waves"; case .nodes: "network"; case .profiles: "square.stack"; case .connections: "arrow.left.arrow.right"; case .rules: "list.bullet.rectangle"; case .logs: "text.alignleft"; case .settings: "gearshape" }
    }
}

struct VeluneRootView: View {
    @Bindable var model: VeluneAppModel
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        Group {
            #if os(macOS)
            NavigationSplitView {
                List(selection: Binding<MainSection?>(get: { model.mainSection }, set: { if let section = $0 { model.mainSection = section } })) {
                    ForEach([MainSection.overview, .nodes, .profiles]) { item in
                        Label(item.rawValue, systemImage: item.symbol).tag(item)
                    }
                    Section("网络活动") {
                        ForEach([MainSection.connections, .rules, .logs]) { item in
                            Label(item.rawValue, systemImage: item.symbol).tag(item)
                        }
                    }
                    Section {
                        Label("设置", systemImage: "gearshape").tag(MainSection.settings)
                    }
                }
                .navigationSplitViewColumnWidth(min: 188, ideal: 210, max: 250)
                .navigationTitle("微澜")
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    MacSidebarStatusBar(model: model)
                }
            } detail: {
                NavigationStack { content(model.mainSection) }.id(model.mainSection)
            }
            #else
            TabView(selection: $model.mainSection) {
                Tab("概览", systemImage: "water.waves", value: MainSection.overview) { NavigationStack { content(.overview) } }
                Tab("代理", systemImage: "network", value: MainSection.nodes) { NavigationStack { content(.nodes) } }
                Tab("配置", systemImage: "square.stack", value: MainSection.profiles) { NavigationStack { content(.profiles) } }
                Tab("设置", systemImage: "gearshape", value: MainSection.settings) { NavigationStack { content(.settings) } }
            }
            #endif
        }
        .environment(model)
        .task(id: catalogKey) {
            let id = model.nodeProfileID
            await model.nodeCollection.bind(id)
            guard !Task.isCancelled, model.nodeProfileID == id else { return }
            await model.offlineCatalog.bind(model.nodes.session == nil ? id : nil)
        }
        .task(id: model.offlineCatalog.prepared?.snapshot.revisionID) {
            let offline = model.offlineCatalog
            guard let prepared = offline.prepared else {
                await model.preselection.bind(profileID: offline.profileID, preparation: nil)
                return
            }
            let identity = await Task.detached {
                RoutingPreparationIdentity(sourceRevisionID: prepared.sourceRevisionID, yaml: prepared.snapshot.yaml)
            }.value
            guard !Task.isCancelled, offline.prepared?.snapshot.revisionID == prepared.snapshot.revisionID else { return }
            await model.preselection.bind(profileID: prepared.snapshot.profileID, preparation: identity)
        }
        #if os(macOS)
        .onChange(of: scenePhase, initial: true) { _, phase in
            model.mainWindowActive = phase == .active
            if phase == .active { Task { await model.appBecameActive() } }
        }
        .onDisappear { model.mainWindowActive = false }
        #endif
        .onChange(of: model.tunnel.activeIdentity, initial: true) { _, _ in Task { await model.refreshRunningLibraryState() } }
        .onChange(of: model.tunnel.phase) { _, _ in model.publishWidgetSnapshot() }
        .onChange(of: model.nodes.mode) { _, _ in model.publishWidgetSnapshot() }
        .onChange(of: model.canPreselect, initial: true) { _, enabled in model.preselection.setEnabled(enabled) }
        .onChange(of: model.tunnel.confirmedSession, initial: true) { _, report in model.nodes.bind(report) }
        .onChange(of: model.nodes.session, initial: true) { _, report in model.connections.bind(report); model.logHistory.bind(report) }
        .sheet(isPresented: $model.importPresented) { ImportProfileView(model: model) }
        .alert("配置已导入", isPresented: Binding(get: { model.importNotice != nil && !model.importPresented }, set: { if !$0 { model.importNotice = nil } })) {
            Button("知道了") { model.importNotice = nil }
        } message: { Text(model.importNotice ?? "") }
        .alert(
            model.pendingQuickDeferredURL != nil ? "外部资源下载失败" : "未完成操作",
            isPresented: Binding(
                get: { model.errorMessage != nil && !model.importPresented },
                set: {
                    if !$0 {
                        model.errorMessage = nil
                        model.pendingQuickDeferredURL = nil
                        model.pendingQuickDeferredName = nil
                    }
                }
            )
        ) {
            if let deferredURL = model.pendingQuickDeferredURL, let deferredName = model.pendingQuickDeferredName {
                Button("仍先保存配置") {
                    model.pendingQuickDeferredURL = nil
                    model.pendingQuickDeferredName = nil
                    Task {
                        _ = await model.performImport(deferred: true) { library in
                            try await library.addSubscription(name: deferredName, url: deferredURL, allowUnpreparedResources: true)
                        }
                    }
                }
            }
            Button("好", role: .cancel) {
                model.errorMessage = nil
                model.pendingQuickDeferredURL = nil
                model.pendingQuickDeferredName = nil
            }
        } message: {
            if model.pendingQuickDeferredURL != nil {
                Text((model.errorMessage ?? "") + "\n\n可以先保存订阅原文，连接网络或切换代理后再在配置详情中准备资源。")
            } else {
                Text(model.errorMessage ?? "")
            }
        }
        .task(id: scenePhase) {
            #if os(iOS)
            if scenePhase == .background {
                VeluneReleaseIdleMemory()
                return
            }
            #endif
            guard scenePhase == .active else { return }
            model.scheduleAutoSubscriptionCheck(reason: .appActive)
            // 事件驱动优先（NEVPNStatusDidChange / NEVPNConfigurationChange）；此处仅作低频兜底对账。
            while !Task.isCancelled {
                let transitioning = [.preparing, .starting, .connecting, .verifying, .disconnecting].contains(model.tunnel.phase)
                if transitioning || model.tunnel.canDisconnect {
                    await model.tunnel.refresh()
                }
                do { try await Task.sleep(for: .seconds(transitioning ? 1.5 : (model.tunnel.canDisconnect ? 5 : 15))) }
                catch { return }
            }
        }
    }

    private var catalogKey: [UUID?] {
        [model.nodeProfileID, model.nodeProfileRevisionID, model.nodes.session?.sessionID]
    }

    @ViewBuilder private func content(_ section: MainSection) -> some View {
        switch section {
        case .overview: VeluneOverviewView(model: model)
        case .nodes: NodeListView(controller: model.nodes, collection: model.nodeCollection, offline: model.offlineCatalog, preselection: model.preselection,
                                  profileID: model.nodeProfileID,
                                  tunnelIsActive: model.tunnel.canDisconnect, synthetic: model.isSyntheticNodeSession)
        case .rules: RuleBrowserView(driver: model.controlDriver, report: model.nodes.session, simulationNotice: model.ruleSimulationNotice)
        case .logs: LogView(driver: model.controlDriver, report: model.nodes.session, host: model.diagnosticState, cache: model.logHistory, recentAttempt: model.tunnel.lastAttempt)
        case .connections: ConnectionListView(controller: model.connections, simulationNotice: model.connectionSimulationNotice)
        case .profiles: ProfileListView(model: model)
        case .settings: VeluneSettingsView(model: model)
        }
    }
}

struct VeluneSettingsView: View {
    @Bindable var model: VeluneAppModel
    var body: some View {
        Form {
            #if os(macOS)
            Section("日常偏好") {
                MacAccessPicker(model: model)
                Toggle("开机自动启动", isOn: Binding(
                    get: { model.systemIntegration.launchAtLoginEnabled },
                    set: { model.systemIntegration.setLaunchAtLogin($0) }
                ))
                LabeledContent("代理助手状态", value: model.systemIntegration.proxyAgentStatusTitle)
                HStack(spacing: 10) {
                    Button("注册/启用代理助手") {
                        Task { await model.systemIntegration.registerProxyAgent() }
                    }
                    Button("打开登录项与扩展") {
                        model.systemIntegration.openLoginItemsSettings()
                    }
                }
                if let notice = model.systemIntegration.lastNotice {
                    Text(notice).font(.footnote).foregroundStyle(.orange)
                }
            }
            #endif
            Section("同步与备份") {
                NavigationLink { SyncSettingsView(controller: model.sync) } label: {
                    LabeledContent {
                        Text(SyncSettingsCopy.title(model.sync.state.phase))
                    } label: { Label("iCloud 同步", systemImage: "icloud") }
                }.accessibilityIdentifier("sync-settings-link")

                if let service = model.backupService {
                    NavigationLink { BackupSettingsView(service: service) { await model.backupDidRestore() } } label: {
                        Label("备份与恢复", systemImage: "externaldrive")
                    }.accessibilityIdentifier("backup-settings-link")
                } else { Label("正在载入备份功能…", systemImage: "externaldrive").foregroundStyle(.secondary) }
                if let service = model.localQueueService {
                    NavigationLink { LocalSyncQueueView(service: service) } label: {
                        Label("同步记录", systemImage: "tray.full")
                    }.accessibilityIdentifier("local-sync-records-link")
                }
            }
            Section("诊断与日志") {
                NavigationLink { GeoDatabaseSettingsView(model: model) } label: {
                    Label("Geo 数据库", systemImage: "globe.asia.australia")
                }.accessibilityIdentifier("geo-database-link")
                NavigationLink { LogView(driver: model.controlDriver, report: model.nodes.session, host: model.diagnosticState, cache: model.logHistory, recentAttempt: model.tunnel.lastAttempt) } label: {
                    Label("日志与诊断", systemImage: "text.alignleft")
                }.accessibilityIdentifier("logs-link")
                Button("复制脱敏诊断", systemImage: "doc.on.doc") { model.copySanitizedDiagnostics() }
            }
            Section("关于") {
                LabeledContent("微澜 · Velune", value: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "—")
                LabeledContent("Mihomo", value: "1.19.34")
                Link("查看内核源代码", destination: URL(string: "https://github.com/MetaCubeX/mihomo/tree/v1.19.34")!)
            }
        }.formStyle(.grouped).veluneTopBarTitle("设置")
        #if os(macOS)
        .onAppear { model.systemIntegration.refresh() }
        #endif
    }
}

extension View {
    /// 统一 iOS 顶层页面为单行醒目大号左对齐标题，与右侧工具按钮同行，保留原生返回按钮标题。
    func veluneTopBarTitle(_ title: String) -> some View {
        #if os(iOS)
        self
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Text(title)
                        .font(.title2.weight(.bold))
                        .foregroundStyle(.primary)
                        .fixedSize()
                        .accessibilityAddTraits(.isHeader)
                }
                .sharedBackgroundVisibility(.hidden)
                ToolbarItem(placement: .principal) {
                    Color.clear.frame(width: 0, height: 0)
                }
                .sharedBackgroundVisibility(.hidden)
            }
        #else
        self.navigationTitle(title)
        #endif
    }
}

#if os(macOS)
private struct MacSidebarStatusBar: View {
    @Bindable var model: VeluneAppModel

    private var dotColor: Color {
        switch model.tunnel.phase {
        case .connected: return .green
        case .failed: return .orange
        case .preparing, .starting, .connecting, .verifying, .reasserting, .disconnecting: return .yellow
        default: return .secondary.opacity(0.6)
        }
    }

    private var statusText: String {
        switch model.tunnel.phase {
        case .connected: return model.macDriver.mode == .system ? "系统代理已开启" : "TUN 已连接"
        case .preparing, .starting, .connecting, .verifying: return "正在连接…"
        case .disconnecting: return "正在断开…"
        case .failed: return "连接未完成"
        default: return "未连接"
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            Divider()
            HStack(spacing: 8) {
                Circle().fill(dotColor).frame(width: 8, height: 8)
                VStack(alignment: .leading, spacing: 1) {
                    Text(statusText).font(.caption.weight(.medium)).lineLimit(1)
                    if let name = model.selected?.name {
                        Text(name).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                Spacer(minLength: 4)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
        }
        .background(.bar)
    }
}
#endif

extension VeluneAppModel {
    var canToggleTunnel: Bool {
        tunnel.phase != .disconnecting && (tunnel.canDisconnect || (selected != nil && tunnel.canConnect && !isBusy && !preselection.saving))
    }

    var connectionBinding: Binding<Bool> {
        Binding(get: { self.tunnel.canDisconnect }, set: { self.changeTunnel(enabled: $0) })
    }

    func changeTunnel(enabled: Bool) {
        guard canToggleTunnel, enabled != tunnel.canDisconnect else { return }
        Task {
            if enabled { await connect() }
            else { await tunnel.disconnect() }
        }
    }
}
