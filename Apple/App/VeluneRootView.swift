import SwiftUI

private enum MainSection: String, CaseIterable, Identifiable {
    case overview = "概览", nodes = "节点", profiles = "配置", connections = "连接", rules = "规则", logs = "日志", settings = "设置"
    var id: Self { self }
    var symbol: String {
        switch self { case .overview: "water.waves"; case .nodes: "network"; case .profiles: "square.stack"; case .connections: "arrow.left.arrow.right"; case .rules: "list.bullet.rectangle"; case .logs: "text.alignleft"; case .settings: "gearshape" }
    }
}

struct VeluneRootView: View {
    @Bindable var model: VeluneAppModel
    @State private var section: MainSection? = .overview
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        Group {
            #if os(macOS)
            NavigationSplitView {
                List(MainSection.allCases, selection: $section) { item in Label(item.rawValue, systemImage: item.symbol).tag(item) }
                    .navigationSplitViewColumnWidth(min: 180, ideal: 210)
                    .navigationTitle("Velune")
            } detail: {
                NavigationStack { content(section ?? .overview) }
            }
            #else
            TabView {
                Tab("概览", systemImage: "water.waves") { NavigationStack { content(.overview) } }
                Tab("节点", systemImage: "network") { NavigationStack { content(.nodes) } }
                Tab("配置", systemImage: "square.stack") { NavigationStack { content(.profiles) } }
                Tab("设置", systemImage: "gearshape") { NavigationStack { content(.settings) } }
            }
            #endif
        }
        .environment(model)
        .onChange(of: model.tunnel.activeIdentity, initial: true) { _, _ in Task { await model.refreshRunningLibraryState() } }
        .onChange(of: model.canPreselect, initial: true) { _, enabled in model.preselection.setEnabled(enabled) }
        .onChange(of: model.tunnel.confirmedSession, initial: true) { _, report in model.nodes.bind(report) }
        .onChange(of: model.nodes.session, initial: true) { _, report in model.connections.bind(report); model.logHistory.bind(report) }
        .sheet(isPresented: $model.importPresented) { ImportProfileView(model: model) }
        .alert("配置已导入", isPresented: Binding(get: { model.importNotice != nil && !model.importPresented }, set: { if !$0 { model.importNotice = nil } })) {
            Button("知道了") { model.importNotice = nil }
        } message: { Text(model.importNotice ?? "") }
        .alert("未完成操作", isPresented: Binding(get: { model.errorMessage != nil && !model.importPresented }, set: { if !$0 { model.errorMessage = nil } })) {
            Button("好", role: .cancel) { model.errorMessage = nil }
        } message: { Text(model.errorMessage ?? "") }
        .task(id: scenePhase) {
            guard scenePhase == .active else { return }
            while !Task.isCancelled {
                await model.tunnel.refresh()
                await model.sync.refresh()
                do { try await Task.sleep(for: .seconds(model.tunnel.canDisconnect ? 2 : 5)) }
                catch { return }
            }
        }
    }

    @ViewBuilder private func content(_ section: MainSection) -> some View {
        switch section {
        case .overview: VeluneOverviewView(model: model)
        case .nodes: NodeListView(controller: model.nodes, collection: model.nodeCollection, offline: model.offlineCatalog, preselection: model.preselection,
                                  profileID: model.nodeProfileID, profileRevisionID: model.nodeProfileRevisionID,
                                  tunnelIsActive: model.tunnel.canDisconnect, synthetic: model.isSyntheticNodeSession)
        case .rules: RuleBrowserView(driver: model.controlDriver, report: model.nodes.session, simulationNotice: model.ruleSimulationNotice)
        case .logs: LogView(driver: model.controlDriver, report: model.nodes.session, host: model.diagnosticState, cache: model.logHistory)
        case .connections: ConnectionListView(controller: model.connections, simulationNotice: model.connectionSimulationNotice)
        case .profiles: ProfileListView(model: model)
        case .settings: VeluneSettingsView(model: model)
        }
    }
}

struct VeluneOverviewView: View {
    @Bindable var model: VeluneAppModel

    var body: some View {
        Form {
            Section {
                LabeledContent {
                    Text(statusTitle).fontWeight(.medium)
                } label: {
                    Label("连接状态", systemImage: "water.waves").foregroundStyle(.tint)
                }
                if let profile = model.running ?? model.selected {
                    LabeledContent(model.running == nil ? "已选配置" : "正在使用", value: profile.name)
                    LabeledContent("来源", value: profile.source == .subscription ? "订阅" : "本地")
                    LabeledContent("上次更新") { Text(profile.updatedAt, format: .dateTime.month().day().hour().minute()) }
                    if let usage = profile.usage {
                        if let used = usage.used {
                            LabeledContent("已用流量", value: ByteCountFormatter.string(fromByteCount: Int64(clamping: used), countStyle: .file))
                        }
                        if let expiry = usage.expiresAt { LabeledContent("到期时间") { Text(expiry, style: .date) } }
                    }
                }
            } footer: {
                if model.tunnel.phase == .unavailable { Text("模拟器可管理配置，连接需使用真实设备。") }
            }
            #if DEBUG && targetEnvironment(simulator)
            if SyntheticLibraryFeedback.enabled {
                Section { Text("本机资料联动测试，不访问 iCloud 或建立隧道。").font(.footnote).foregroundStyle(.secondary) }
            }
            #endif
            Section {
                NavigationLink { ConnectionListView(controller: model.connections, simulationNotice: model.connectionSimulationNotice) } label: {
                    Label("活跃连接", systemImage: "arrow.left.arrow.right")
                }.accessibilityIdentifier("active-connections-link")
                NavigationLink { RuleBrowserView(driver: model.controlDriver, report: model.nodes.session, simulationNotice: model.ruleSimulationNotice) } label: {
                    Label("运行规则", systemImage: "list.bullet.rectangle")
                }.accessibilityIdentifier("runtime-rules-link")
            }
            RunningLibraryNotice(state: model.runningLibraryState)
            if let notice = model.preparationNotice { Section { Text(notice).font(.footnote).foregroundStyle(.secondary) } }
            Section("当前配置") {
                if model.profiles.isEmpty {
                    ContentUnavailableView {
                        Label("从一份配置开始", systemImage: "square.stack")
                    } description: {
                        Text("导入订阅链接或本地 YAML，管理你的连接。")
                    } actions: {
                        Button("导入配置") { model.importPresented = true }.buttonStyle(.bordered)
                    }
                } else {
                    Picker("下次连接使用", selection: Binding(get: { model.selectedID }, set: { id in
                        if let id { Task { await model.select(id) } }
                    })) {
                        Text("选择配置").tag(nil as UUID?)
                        ForEach(model.profiles) { Text($0.name).tag(Optional($0.id)) }
                    }
                    .accessibilityIdentifier("next-connection-profile")
                    .disabled(model.isBusy)
                }
            }
            if let failure = model.tunnel.failure, failure != .unsupportedEnvironment {
                Section {
                    Label(AppErrorText.message(failure), systemImage: "exclamationmark.circle")
                        .foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
        .navigationTitle("微澜")
        .toolbar {
            ToolbarItem(placement: .navigation) {
                Toggle("连接", isOn: Binding(get: { model.tunnel.canDisconnect }, set: { enabled in
                    Task {
                        if enabled { await model.connect() }
                        else { await model.tunnel.disconnect() }
                    }
                }))
                .toggleStyle(.switch).labelsHidden().controlSize(.small)
                .disabled(!model.tunnel.canDisconnect && (model.selected == nil || !model.tunnel.canConnect || model.isBusy))
                .accessibilityIdentifier("overview-connect")
            }
            ToolbarItem(placement: .primaryAction) {
                Button("导入配置", systemImage: "plus") { model.importPresented = true }.accessibilityIdentifier("import-profile")
            }
        }
    }

    private var statusTitle: String {
        switch model.tunnel.phase {
        case .unconfigured, .disconnected: "未连接"
        case .preparing: "正在准备配置"
        case .starting, .connecting: "正在连接"
        case .verifying: "正在确认连接"
        case .connected: "隧道已连接"
        case .reasserting: "正在恢复连接"
        case .disconnecting: "正在断开"
        case .unavailable: "未连接"
        case .failed: "连接未完成"
        }
    }
}

struct VeluneSettingsView: View {
    @Bindable var model: VeluneAppModel
    var body: some View {
        Form {
            Section("同步") {
                NavigationLink { SyncSettingsView(controller: model.sync) } label: {
                    LabeledContent("iCloud", value: SyncSettingsCopy.title(model.sync.state.phase))
                }.accessibilityIdentifier("sync-settings-link")
            }
            Section("资料") {
                if let service = model.backupService {
                    NavigationLink { BackupSettingsView(service: service) { await model.backupDidRestore() } } label: {
                        Label("备份与恢复", systemImage: "externaldrive")
                    }.accessibilityIdentifier("backup-settings-link")
                } else { Label("正在载入备份功能…", systemImage: "externaldrive").foregroundStyle(.secondary) }
            }
            if let service = model.localQueueService {
                Section("本机记录") {
                    NavigationLink { LocalSyncQueueView(service: service) } label: {
                        Label("同步记录", systemImage: "tray.full")
                    }.accessibilityIdentifier("local-sync-records-link")
                }
            }
            Section("诊断") {
                NavigationLink { LogView(driver: model.controlDriver, report: model.nodes.session, host: model.diagnosticState, cache: model.logHistory) } label: {
                    Label("日志与诊断", systemImage: "text.alignleft")
                }.accessibilityIdentifier("logs-link")
            }
            Section("关于") {
                LabeledContent("Velune", value: "0.1.0")
                LabeledContent("Mihomo", value: "1.19.34")
                Text("包含已记录的并发修复补丁。").font(.footnote).foregroundStyle(.secondary)
                Link("查看内核源代码", destination: URL(string: "https://github.com/MetaCubeX/mihomo/tree/v1.19.34")!)
            }
        }.formStyle(.grouped).navigationTitle("设置")
    }
}
