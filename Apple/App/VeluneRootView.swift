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
                        // 按当前需求暂时屏蔽侧边栏「运行规则」入口，保留 MainSection.rules 与底层规则视图以便后续恢复。
                        ForEach([MainSection.connections, .logs]) { item in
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
                if !MacProxyDriver.isTunnelExtensionEmbedded {
                    Text("当前为独立分发版，使用系统代理模式；TUN 扩展仅包含于本机 Xcode 开发构建。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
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
            Section("软件更新") {
                Toggle("自动检查更新", isOn: Binding(
                    get: { model.updater.automaticallyChecksForUpdates },
                    set: { model.updater.setAutomaticChecks($0) }
                ))
                .disabled(!model.updater.isConfigured)
                LabeledContent("当前版本", value: AppVersionInfo.displayVersion)
                Button("检查更新…") {
                    model.updater.checkForUpdates()
                }
                .disabled(!model.updater.canCheckForUpdates)
                Text(model.updater.statusHint)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            MacProxyPortSettingsSection(model: model)
            #endif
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
                #if os(iOS)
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
                #endif
                Button("复制脱敏诊断", systemImage: "doc.on.doc") { model.copySanitizedDiagnostics() }
            }
            #if os(iOS)
            IOSSoftwareUpdateSection(model: model)
            #endif
            Section("关于") {
                LabeledContent("微澜 · Velune", value: AppVersionInfo.displayVersion)
                LabeledContent("Mihomo 内核", value: AppVersionInfo.mihomoVersion)
                Link("GitHub 仓库", destination: AppVersionInfo.repositoryURL)
                Link("查看内核源代码", destination: AppVersionInfo.coreSourceURL)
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

#if os(iOS)
private struct IOSSoftwareUpdateSection: View {
    @Bindable var model: VeluneAppModel

    var body: some View {
        Section {
            LabeledContent("当前版本", value: AppVersionInfo.displayVersion)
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
        } header: {
            Text("软件更新")
        } footer: {
            Text("仅检查 GitHub Releases 中的 ios-v* 正式标签，与 macOS 版本独立发布。下载未签名 IPA 后可使用 Xcode 工具链重签名安装。")
        }
    }
}
#endif

#if os(macOS)
private struct MacProxyPortSettingsSection: View {
    @Bindable var model: VeluneAppModel
    @State private var portText = ""
    @State private var allowLAN = false
    @State private var validationNotice: String?
    @State private var savedNotice: String?
    @State private var copiedCommand = false

    private var parsedPort: Int? {
        guard let value = Int(portText.trimmingCharacters(in: .whitespacesAndNewlines)),
              value == 0 || (1024...65535).contains(value) else { return nil }
        return value
    }

    private var activeDisplayPort: Int {
        if model.tunnel.canDisconnect, let runningPort = model.macDriver.port {
            return runningPort
        }
        return model.macDriver.configuredPort == 0 ? 7890 : model.macDriver.configuredPort
    }

    private var shellCommand: String {
        let port = activeDisplayPort
        return "export https_proxy=http://127.0.0.1:\(port) http_proxy=http://127.0.0.1:\(port) all_proxy=socks5://127.0.0.1:\(port)"
    }

    private var hasChanges: Bool {
        guard let parsedPort else { return false }
        return parsedPort != model.macDriver.configuredPort || allowLAN != model.macDriver.allowLAN
    }

    var body: some View {
        Section {
            HStack {
                Text("混合代理端口（HTTP / SOCKS5）")
                Spacer()
                TextField("7890", text: $portText)
                    .textFieldStyle(.roundedBorder)
                    .multilineTextAlignment(.trailing)
                    .frame(width: 92)
                Button("默认 7890") {
                    portText = "7890"
                    validationNotice = nil
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }

            Toggle("允许局域网连接", isOn: $allowLAN)

            if let validationNotice {
                Text(validationNotice).font(.caption).foregroundStyle(.red)
            } else if let savedNotice {
                Text(savedNotice).font(.caption).foregroundStyle(Color("VeluneAccent"))
            }

            HStack(spacing: 10) {
                Button("保存端口设置") {
                    save(reconnect: false)
                }
                .disabled(!hasChanges)

                if model.tunnel.canDisconnect && model.macDriver.mode == .system && hasChanges {
                    Button("保存并重新连接") {
                        save(reconnect: true)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(Color("VeluneAccent"))
                }
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("终端代理命令").font(.caption).foregroundStyle(.secondary)
                HStack(spacing: 8) {
                    Text(shellCommand)
                        .font(.caption.monospaced())
                        .textSelection(.enabled)
                        .lineLimit(2)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Button(copiedCommand ? "已复制" : "复制") {
                        model.copyTextToPasteboard(shellCommand)
                        copiedCommand = true
                        Task {
                            try? await Task.sleep(for: .seconds(1.5))
                            copiedCommand = false
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }
        } header: {
            Text("代理端口")
        } footer: {
            Text("输入 1024–65535 的端口，填 0 表示启动时自动分配；同一端口同时支持 HTTP 与 SOCKS4/5。修改后需重新连接生效。")
        }
        .onAppear {
            portText = String(model.macDriver.configuredPort)
            allowLAN = model.macDriver.allowLAN
        }
    }

    private func save(reconnect: Bool) {
        guard let port = parsedPort else {
            validationNotice = "请输入 1024–65535 之间的端口，或填 0 使用自动分配。"
            savedNotice = nil
            return
        }
        validationNotice = nil
        model.macDriver.applyPortSettings(port: port, allowLAN: allowLAN)
        if reconnect {
            savedNotice = "已保存，正在重新连接…"
            Task {
                await model.tunnel.disconnect()
                await model.connect()
            }
        } else {
            savedNotice = model.tunnel.canDisconnect ? "已保存，重新连接后生效。" : "端口设置已保存。"
        }
    }
}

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
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Circle().fill(dotColor).frame(width: 8, height: 8)
                    VStack(alignment: .leading, spacing: 1) {
                        HStack(spacing: 4) {
                            Text(statusText).font(.caption.weight(.medium)).lineLimit(1)
                            if model.tunnel.phase == .connected, model.macDriver.mode == .system, let port = model.macDriver.port {
                                Text(":\(port)").font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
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
