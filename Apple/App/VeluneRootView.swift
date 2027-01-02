import SwiftUI

enum MainSection: String, CaseIterable, Identifiable {
    case overview = "概览", nodes = "代理", profiles = "配置", connections = "连接", connectivity = "访问测试", rules = "规则", logs = "日志", coreSettings = "核心设置", settings = "设置"
    var id: Self { self }
    var symbol: String {
        switch self { case .overview: "water.waves"; case .nodes: "network"; case .profiles: "square.stack"; case .connections: "arrow.left.arrow.right"; case .connectivity: "speedometer"; case .rules: "list.bullet.rectangle"; case .logs: "text.alignleft"; case .coreSettings: "slider.horizontal.3"; case .settings: "gearshape" }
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
                        // 按当前需求暂时屏蔽侧边栏「运行规则」入口，保留 MainSection.rules 与底层规则视图以便后续恢复。
                        ForEach([MainSection.connections, .connectivity, .logs]) { item in
                            Label(item.rawValue, systemImage: item.symbol).tag(item)
                        }
                    }
                    Section("系统") {
                        Label(MainSection.coreSettings.rawValue, systemImage: MainSection.coreSettings.symbol).tag(MainSection.coreSettings)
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
        .onChange(of: model.nodes.session, initial: true) { _, report in
            model.connections.bind(report)
            model.logHistory.bind(report)
            #if os(macOS)
            model.trafficMonitor.bind(session: report, driver: model.controlDriver)
            #endif
        }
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
            #if os(iOS)
            model.iosUpdater.checkIfDue()
            #endif
            model.scheduleAutoSubscriptionCheck(reason: .appActive)
            // 前台停留或长期连接期间每 5 分钟执行一次纯内存到期检查，避免 iOS 无定期检查导致订阅不更新。
            let clock = ContinuousClock()
            var lastPeriodicCheck = clock.now
            // 事件驱动优先（NEVPNStatusDidChange / NEVPNConfigurationChange）；此处仅作低频兜底对账。
            while !Task.isCancelled {
                let transitioning = [.preparing, .starting, .connecting, .verifying, .disconnecting].contains(model.tunnel.phase)
                if transitioning || model.tunnel.canDisconnect {
                    await model.tunnel.refresh()
                }
                if clock.now - lastPeriodicCheck >= .seconds(5 * 60) {
                    lastPeriodicCheck = clock.now
                    model.scheduleAutoSubscriptionCheck(reason: .periodic)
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
        case .connectivity: SiteConnectivityView(model: model)
        case .profiles: ProfileListView(model: model)
        case .coreSettings: CoreSettingsView(model: model)
        case .settings: VeluneSettingsView(model: model)
        }
    }
}

struct VeluneSettingsView: View {
    @Bindable var model: VeluneAppModel
    var body: some View {
        #if os(macOS)
        MacSettingsView(model: model)
        #else
        Form {
            Section("核心") {
                NavigationLink {
                    CoreSettingsView(model: model)
                } label: {
                    LabeledContent {
                        Text(model.coreSettings.summaryText)
                    } label: {
                        Label("核心设置", systemImage: "slider.horizontal.3")
                    }
                }
                .accessibilityIdentifier("core-settings-link")
            }
            Section("同步与备份") {
                NavigationLink {
                    SyncAndBackupView(model: model)
                } label: {
                    LabeledContent {
                        Text(SyncSettingsCopy.title(model.sync.state.phase))
                    } label: {
                        Label("iCloud 同步与备份", systemImage: "icloud")
                    }
                }
                .accessibilityIdentifier("sync-settings-link")
            }
            Section("诊断与日志") {
                NavigationLink { GeoDatabaseSettingsView(model: model) } label: {
                    Label("Geo 数据库", systemImage: "globe.asia.australia")
                }.accessibilityIdentifier("geo-database-link")
                NavigationLink { LogView(driver: model.controlDriver, report: model.nodes.session, host: model.diagnosticState, cache: model.logHistory, recentAttempt: model.tunnel.lastAttempt) } label: {
                    Label("日志与诊断", systemImage: "text.alignleft")
                }.accessibilityIdentifier("logs-link")
                if let footprint = model.tunnel.confirmedSession?.memoryFootprintBytes {
                    LabeledContent("扩展物理内存") {
                        Text(String(format: "%.1f / 50.0 MiB", Double(footprint) / 1_048_576.0))
                            .monospacedDigit()
                            .foregroundStyle(footprint > 40 * 1_048_576 ? .orange : .secondary)
                    }
                }
                Button("复制生命周期日志", systemImage: "doc.on.doc") {
                    model.copyLifecycleJournal()
                }
                .accessibilityIdentifier("ios-copy-lifecycle-journal")
                Button("复制脱敏诊断", systemImage: "doc.on.doc") { model.copySanitizedDiagnostics() }
            }
            IOSSoftwareUpdateSection(model: model)
            Section("关于") {
                LabeledContent("微澜 · Velune", value: AppVersionInfo.displayVersion)
                LabeledContent("Mihomo 内核", value: AppVersionInfo.mihomoVersion)
                Link("GitHub 仓库", destination: AppVersionInfo.repositoryURL)
                Link("查看内核源代码", destination: AppVersionInfo.coreSourceURL)
            }
        }.formStyle(.grouped).veluneTopBarTitle("设置")
        #endif
    }
}

extension View {
    /// 统一 iOS 顶层页面为单行醒目大号左对齐标题，与右侧工具按钮同行，保留原生返回按钮标题。
    func veluneTopBarTitle(_ title: String, badge: String? = nil) -> some View {
        #if os(iOS)
        self
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(title)
                            .font(.title2.weight(.bold))
                            .foregroundStyle(.primary)
                            .accessibilityAddTraits(.isHeader)
                        if let badge, !badge.isEmpty {
                            Text(badge)
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                                .accessibilityIdentifier("overview-app-version")
                        }
                    }
                    .fixedSize()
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

#if os(iOS)
private struct IOSSoftwareUpdateSection: View {
    @Bindable var model: VeluneAppModel
    @Environment(\.openURL) private var openURL
    @State private var otaDraft = ""
    @State private var otaError: String?
    @State private var showingOTAEditor = false

    var body: some View {
        Section {
            LabeledContent("当前版本", value: AppVersionInfo.displayVersion)
            if model.iosUpdater.isTestBuild {
                LabeledContent("更新通道", value: "自测版，已停用更新")
            } else {
                updateControls
            }
        } header: {
            Text("软件更新")
        } footer: {
            if !model.iosUpdater.isTestBuild {
                Text(model.iosUpdater.isOTAConfigured
                     ? "私有版会自动检查更新。点击安装后，请在系统弹窗中确认。"
                     : "公开版检查 GitHub Releases 的 iOS 正式版本，下载后需要自行签名。")
            }
        }
    }

    @ViewBuilder private var updateControls: some View {
        LabeledContent("更新通道", value: model.iosUpdater.isOTAConfigured ? "私有 OTA 无线安装" : "GitHub Releases")
        switch model.iosUpdater.phase {
        case .checking:
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("正在检查新版本…")
                    .foregroundStyle(.secondary)
            }
        case .upToDate:
            LabeledContent("更新状态") {
                Text("已是最新正式版")
                    .foregroundStyle(.secondary)
            }
        case .otaUpToDate(let candidate):
            LabeledContent("更新状态") {
                Text("已是最新（\(candidate.versionLabel)）")
                    .foregroundStyle(.secondary)
            }
            Button("重新无线安装") {
                openURL(candidate.installURL)
            }
        case .otaUpdateAvailable(let candidate):
            LabeledContent("发现新版本", value: candidate.versionLabel)
            if let notes = candidate.manifest.releaseNotes {
                Text(notes)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            Button {
                openURL(candidate.installURL)
            } label: {
                Label("立即无线安装", systemImage: "arrow.down.app.fill")
                    .fontWeight(.semibold)
            }
        case .updateAvailable(let release):
            LabeledContent("发现新版本", value: release.versionLabel)
            Link("前往 Releases 下载未签名 IPA", destination: release.htmlURL)
        case .failed(let message):
            Text(message)
                .font(.footnote)
                .foregroundStyle(.secondary)
        case .idle:
            EmptyView()
        }
        Button("检查更新") {
            model.iosUpdater.checkNow()
        }
        .disabled(model.iosUpdater.phase == .checking)
        if let checkedAt = model.iosUpdater.lastCheckedAt {
            LabeledContent("上次检查", value: checkedAt.displayDateTime)
        }

        if !model.iosUpdater.usesBundledFeed {
            DisclosureGroup("私有 OTA 清单地址", isExpanded: $showingOTAEditor) {
                TextField("https://your-host/velune-ota/manifest.plist", text: $otaDraft)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                    .font(.footnote.monospaced())
                if let otaError {
                    Text(otaError)
                        .font(.caption)
                        .foregroundStyle(.red)
                }
                HStack {
                    Button("保存并检查") {
                        let error = model.iosUpdater.updateOTAManifestURL(otaDraft)
                        otaError = error
                        if error == nil {
                            otaDraft = model.iosUpdater.otaManifestURLString
                            if model.iosUpdater.isOTAConfigured {
                                model.iosUpdater.checkNow()
                            }
                        }
                    }
                    Spacer()
                    if model.iosUpdater.isOTAConfigured {
                        Button("清除", role: .destructive) {
                            otaDraft = ""
                            otaError = nil
                            model.iosUpdater.updateOTAManifestURL("")
                        }
                    }
                }
            }
            .onAppear {
                otaDraft = model.iosUpdater.otaManifestURLString
            }
        }
    }
}
#endif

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
        case .connected: return model.macDriver.accessStatusSummary
        case .preparing, .starting, .connecting, .verifying: return "正在启动…"
        case .disconnecting: return "正在停止…"
        case .failed: return "连接未完成"
        default: return "未启动"
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            Divider()
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Circle().fill(dotColor).frame(width: 8, height: 8)
                    VStack(alignment: .leading, spacing: 1) {
                        HStack(spacing: 4) {
                            Text(statusText).font(.caption.weight(.medium)).lineLimit(1)
                            if model.tunnel.phase == .connected {
                                if model.macDriver.isTunActive, let device = model.macDriver.activeTunDeviceName {
                                    Text(device).font(.caption2.monospaced()).foregroundStyle(.secondary)
                                }
                                if let port = model.macDriver.activeMixedPort, port > 0 {
                                    Text(":\(port)").font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
                                }
                            }
                        }
                        if let name = model.selected?.name {
                            Text(name).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                        }
                    }
                    Spacer(minLength: 4)
                    Text(AppVersionInfo.shortLabel)
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                if model.tunnel.phase == .connected {
                    HStack(spacing: 8) {
                        Text("↓ \(model.trafficMonitor.currentDownRate.formatted(.byteCount(style: .file)))/s")
                        Text("↑ \(model.trafficMonitor.currentUpRate.formatted(.byteCount(style: .file)))/s")
                        Spacer(minLength: 0)
                    }
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                }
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
