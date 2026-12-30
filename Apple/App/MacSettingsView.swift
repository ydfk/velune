#if os(macOS)
import SwiftUI

/// 对标 Clash Verge Rev 的 macOS 设置页：聚焦系统代理/开机启动/界面行为/延迟测试/目录与数据/更新。
/// 核心覆写与代理端口已收拢至侧边栏独立的「核心设置」页面，避免重复入口。
struct MacSettingsView: View {
    @Bindable var model: VeluneAppModel
    @State private var bypassText = ""
    @State private var bypassSavedNotice: String?
    @State private var delayURLText = ""
    @State private var delayURLNotice: String?
    @State private var delayURLError: String?
    @State private var runtimeViewer: YAMLPreviewPayload?
    @State private var loadingRuntimeYAML = false
    @State private var runtimeActionMessage: String?

    private var activeTargetProfileID: UUID? {
        model.tunnel.activeIdentity?.profileID ?? model.selectedID
    }

    var body: some View {
        Form {
            systemSection
            appearanceAndMenuBarSection
            delayTestSection
            dataAndDirectoriesSection
            softwareUpdateSection
            aboutSection
        }
        .formStyle(.grouped)
        .navigationTitle("设置")
        .onAppear {
            model.systemIntegration.refresh()
            syncEditableFields()
        }
        .sheet(item: $runtimeViewer) { payload in
            YAMLViewerSheet(
                title: payload.title,
                notice: payload.notice,
                content: payload.content,
                onRevealInFinder: activeTargetProfileID.map { targetID in
                    {
                        if let error = await model.revealReadOnlyRuntimeConfigInFinder(for: targetID) {
                            runtimeActionMessage = error
                        }
                    }
                }
            )
        }
    }

    // MARK: - 系统设置

    private var systemSection: some View {
        Section {
            Toggle("启用系统代理", isOn: Binding(
                get: { model.macDriver.isCoreRunning ? model.macDriver.isSystemProxyActive : model.macDriver.systemProxyEnabled },
                set: { enabled in Task { await model.setMacSystemProxyEnabled(enabled) } }
            ))
            .disabled(model.macDriver.isTogglingAccessMode)

            if MacProxyDriver.isTunDaemonEmbedded {
                Toggle("启用 TUN 模式（虚拟网卡）", isOn: Binding(
                    get: { model.macDriver.isCoreRunning ? model.macDriver.isTunActive : model.macDriver.tunEnabled },
                    set: { enabled in Task { await model.setMacTunEnabled(enabled) } }
                ))
                .disabled(model.macDriver.isTogglingAccessMode)
            } else {
                Text("当前应用包缺少 TUN 后台服务组件，仅可使用系统代理模式。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            Toggle("开机自动启动", isOn: Binding(
                get: { model.systemIntegration.launchAtLoginEnabled },
                set: { model.systemIntegration.setLaunchAtLogin($0) }
            ))
            Toggle("启动后自动连接", isOn: prefBinding(\.autoConnectOnLaunch))
            Toggle("系统代理绕过局域网与本地地址", isOn: prefBinding(\.useSystemProxyBypass))

            if model.appPreferences.useSystemProxyBypass {
                VStack(alignment: .leading, spacing: 6) {
                    Text("系统代理绕过列表（每行或逗号分隔，支持通配符与网段）")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    TextEditor(text: $bypassText)
                        .font(.caption.monospaced())
                        .frame(minHeight: 74, maxHeight: 130)
                        .scrollContentBackground(.hidden)
                        .background(Color.primary.opacity(0.04), in: .rect(cornerRadius: 8, style: .continuous))
                    HStack(spacing: 10) {
                        Button("保存绕过列表") {
                            saveBypassDomains()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        Button("恢复默认") {
                            bypassText = AppPreferences.defaultSystemProxyBypassDomains.joined(separator: "\n")
                            saveBypassDomains()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        if let bypassSavedNotice {
                            Text(bypassSavedNotice)
                                .font(.caption)
                                .foregroundStyle(Color("VeluneAccent"))
                        }
                    }
                }
                .padding(.vertical, 2)
            }

            LabeledContent("代理助手状态（系统代理）", value: model.systemIntegration.proxyAgentStatusTitle)
            LabeledContent("TUN 服务状态（虚拟网卡）", value: model.systemIntegration.tunDaemonStatusTitle)
            HStack(spacing: 10) {
                Button("注册代理助手") {
                    Task { await model.systemIntegration.registerProxyAgent() }
                }
                Button("注册 TUN 服务") {
                    Task { await model.systemIntegration.registerTunDaemon() }
                }
                Button("打开登录项与扩展") {
                    model.systemIntegration.openLoginItemsSettings()
                }
                Button("打开网络设置") {
                    model.openSystemNetworkSettings()
                }
            }
            if let notice = model.systemIntegration.lastNotice {
                Text(notice).font(.footnote).foregroundStyle(.orange)
            }
        } header: {
            Text("系统设置")
        } footer: {
            Text("系统代理与 TUN 模式可独立开关：运行中关闭 TUN 或系统代理时，代理核心与本地混合端口保持运行。绕过列表会在启用系统代理时同步写入 macOS「网络 → 代理」忽略清单，断开后保守恢复。修改绕过列表后重新连接生效。")
        }
    }

    // MARK: - 界面与行为

    private var appearanceAndMenuBarSection: some View {
        Section {
            Picker("外观主题", selection: prefBinding(\.appearance)) {
                ForEach(AppAppearanceMode.allCases) { mode in
                    Text(mode.title).tag(mode)
                }
            }
            .pickerStyle(.segmented)

            Toggle("菜单栏显示实时网速", isOn: prefBinding(\.showMenuBarSpeed))
        } header: {
            Text("界面与行为")
        } footer: {
            Text("开启后将在顶部状态栏图标旁紧凑显示当前下载与上传速率（仅在已连接时展示）。")
        }
    }

    // MARK: - 延迟测试

    private var delayTestSection: some View {
        Section {
            LabeledContent("默认测速链接") {
                HStack(spacing: 8) {
                    TextField("", text: $delayURLText, prompt: Text(AppPreferences.defaultDelayTestURL))
                        .labelsHidden()
                        .textFieldStyle(.roundedBorder)
                        .font(.callout.monospaced())
                        .frame(minWidth: 240, maxWidth: 340)
                        .onSubmit { saveDelayURL() }
                    Menu("预设") {
                        ForEach(AppPreferences.delayTestURLPresets, id: \.url) { preset in
                            Button(preset.title) {
                                delayURLText = preset.url
                                saveDelayURL()
                            }
                        }
                    }
                    .controlSize(.small)
                    Button("保存") {
                        saveDelayURL()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }
            if let delayURLError {
                Text(delayURLError).font(.caption).foregroundStyle(.red)
            } else if let delayURLNotice {
                Text(delayURLNotice).font(.caption).foregroundStyle(Color("VeluneAccent"))
            }

            Picker("测速超时时间", selection: delayTimeoutBinding) {
                ForEach(AppPreferences.delayTestTimeoutPresets, id: \.self) { ms in
                    Text("\(ms / 1000) 秒").tag(ms)
                }
            }
        } header: {
            Text("延迟测试")
        } footer: {
            Text("仅接受不含用户名/密码的 HTTP 或 HTTPS 地址。修改后将立即用于代理页面中的单节点与批量测速。")
        }
    }

    // MARK: - 目录与数据

    private var dataAndDirectoriesSection: some View {
        Section {
            Button {
                Task { await openRuntimeYAML() }
            } label: {
                HStack {
                    Label("查看当前运行配置", systemImage: "doc.text")
                    Spacer()
                    if loadingRuntimeYAML {
                        ProgressView().controlSize(.small)
                    }
                }
            }
            .disabled(loadingRuntimeYAML || activeTargetProfileID == nil)

            Button {
                Task { await revealRuntimeConfig() }
            } label: {
                Label("打开只读配置目录（访达）", systemImage: "folder")
            }
            .disabled(activeTargetProfileID == nil)

            Button {
                model.openAppDataDirectoryInFinder()
            } label: {
                Label("打开应用数据目录（访达）", systemImage: "externaldrive")
            }

            if let runtimeActionMessage {
                Text(runtimeActionMessage)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }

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

            NavigationLink {
                GeoDatabaseSettingsView(model: model)
            } label: {
                Label("Geo 数据库", systemImage: "globe.asia.australia")
            }
            .accessibilityIdentifier("geo-database-link")

            NavigationLink {
                LogView(
                    driver: model.controlDriver,
                    report: model.nodes.session,
                    host: model.diagnosticState,
                    cache: model.logHistory,
                    recentAttempt: model.tunnel.lastAttempt
                )
            } label: {
                Label("日志与诊断", systemImage: "text.alignleft")
            }
            .accessibilityIdentifier("logs-link")

            Button("复制脱敏诊断", systemImage: "doc.on.doc") {
                model.copySanitizedDiagnostics()
            }
        } header: {
            Text("目录、同步与诊断")
        } footer: {
            Text("「打开只读配置目录」会导出已加锁的只读 YAML 副本并在访达中选中，修改该副本不会影响受校验保护的内部运行快照。")
        }
    }

    // MARK: - 软件更新与关于

    private var softwareUpdateSection: some View {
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
    }

    private var aboutSection: some View {
        Section("关于") {
            LabeledContent("微澜 · Velune", value: AppVersionInfo.displayVersion)
            LabeledContent("Mihomo 内核", value: AppVersionInfo.mihomoVersion)
            Link("GitHub 仓库", destination: AppVersionInfo.repositoryURL)
            Link("查看内核源代码", destination: AppVersionInfo.coreSourceURL)
        }
    }

    // MARK: - 绑定与操作

    private func prefBinding<Value: Equatable>(_ keyPath: WritableKeyPath<AppPreferences, Value>) -> Binding<Value> {
        Binding(
            get: { model.appPreferences[keyPath: keyPath] },
            set: { newValue in
                var updated = model.appPreferences
                guard updated[keyPath: keyPath] != newValue else { return }
                updated[keyPath: keyPath] = newValue
                model.updateAppPreferences(updated)
            }
        )
    }

    private var delayTimeoutBinding: Binding<Int> {
        Binding(
            get: { model.appPreferences.clampedDelayTestTimeoutMs },
            set: { newValue in
                var updated = model.appPreferences
                updated.delayTestTimeoutMs = newValue
                model.updateAppPreferences(updated)
            }
        )
    }

    private func syncEditableFields() {
        bypassText = model.appPreferences.normalizedBypassDomains.joined(separator: "\n")
        delayURLText = model.appPreferences.normalizedDelayTestURL
    }

    private func saveBypassDomains() {
        let parsed = AppPreferences.parseBypassDomains(bypassText)
        var updated = model.appPreferences
        updated.systemProxyBypassDomains = parsed
        model.updateAppPreferences(updated)
        bypassText = updated.normalizedBypassDomains.joined(separator: "\n")
        bypassSavedNotice = model.tunnel.canDisconnect ? "已保存，重新连接后生效" : "已保存"
    }

    private func saveDelayURL() {
        guard let normalized = AppPreferences.normalizeDelayTestURL(delayURLText) else {
            delayURLError = "请输入有效的 HTTP 或 HTTPS 测速链接（不可包含账号或密码）。"
            delayURLNotice = nil
            return
        }
        delayURLError = nil
        var updated = model.appPreferences
        updated.delayTestURL = normalized
        model.updateAppPreferences(updated)
        delayURLText = normalized
        delayURLNotice = "已保存并立即生效"
    }

    private func openRuntimeYAML() async {
        guard let targetID = activeTargetProfileID else {
            runtimeActionMessage = "请先选择一份配置。"
            return
        }
        loadingRuntimeYAML = true
        runtimeActionMessage = nil
        defer { loadingRuntimeYAML = false }
        switch await model.loadRuntimeYAML(for: targetID) {
        case .loaded(let text, let title, let notice):
            runtimeViewer = YAMLPreviewPayload(title: title, notice: notice, content: text)
        case .unavailable(let message):
            runtimeActionMessage = message
        }
    }

    private func revealRuntimeConfig() async {
        guard let targetID = activeTargetProfileID else {
            runtimeActionMessage = "请先选择一份配置。"
            return
        }
        runtimeActionMessage = await model.revealReadOnlyRuntimeConfigInFinder(for: targetID)
    }
}

/// 混合代理端口与局域网监听设置（置于 macOS「核心设置」页面顶部）。
struct MacProxyPortSettingsSection: View {
    @Bindable var model: VeluneAppModel
    @State private var portText = ""
    @State private var lastFixedPort = "7890"
    @State private var randomPort = false
    @State private var allowLAN = false
    @State private var validationNotice: String?
    @State private var savedNotice: String?
    @State private var copiedCommand = false

    private var parsedPort: Int? {
        if randomPort { return 0 }
        guard let value = Int(portText.trimmingCharacters(in: .whitespacesAndNewlines)),
              (1024...65535).contains(value) else { return nil }
        return value
    }

    private var activeDisplayPort: Int {
        if model.tunnel.canDisconnect, let runningPort = model.macDriver.activeMixedPort {
            return runningPort
        }
        return model.macDriver.configuredPort == 0 ? 7890 : model.macDriver.configuredPort
    }

    private var listenAddressText: String {
        let host = model.macDriver.allowLAN ? "0.0.0.0" : "127.0.0.1"
        return "\(host):\(activeDisplayPort)"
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
            Toggle("启动时随机端口", isOn: $randomPort)
                .onChange(of: randomPort) { _, isRandom in
                    validationNotice = nil
                    if !isRandom, (Int(portText) ?? 0) < 1024 {
                        portText = lastFixedPort
                    }
                }

            if !randomPort {
                LabeledContent("混合代理端口（HTTP / SOCKS5）") {
                    HStack(spacing: 8) {
                        TextField("", text: $portText, prompt: Text("7890"))
                            .labelsHidden()
                            .textFieldStyle(.roundedBorder)
                            .multilineTextAlignment(.trailing)
                            .monospacedDigit()
                            .frame(width: 88)
                            .onChange(of: portText) { _, newValue in
                                if let value = Int(newValue), (1024...65535).contains(value) {
                                    lastFixedPort = String(value)
                                }
                            }
                        Button("重置默认") {
                            portText = "7890"
                            lastFixedPort = "7890"
                            validationNotice = nil
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(portText == "7890")
                    }
                }
            }

            Toggle("允许局域网连接", isOn: $allowLAN)

            if model.tunnel.canDisconnect && model.macDriver.activeMixedPort != nil {
                LabeledContent("当前监听地址") {
                    Text(listenAddressText)
                        .font(.callout.monospaced())
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
            }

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

                if model.tunnel.canDisconnect && model.macDriver.activeMixedPort != nil && hasChanges {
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
            Text("固定端口范围 1024–65535，同一端口同时支持 HTTP 与 SOCKS4/5；开启随机端口后每次启动由系统自动分配。修改后需重新连接生效。")
        }
        .onAppear {
            let stored = model.macDriver.configuredPort
            randomPort = stored == 0
            portText = stored == 0 ? lastFixedPort : String(stored)
            if stored >= 1024 { lastFixedPort = String(stored) }
            allowLAN = model.macDriver.allowLAN
        }
    }

    private func save(reconnect: Bool) {
        guard let port = parsedPort else {
            validationNotice = "请输入 1024–65535 之间的端口，或开启「启动时随机端口」。"
            savedNotice = nil
            return
        }
        validationNotice = nil
        model.macDriver.applyPortSettings(port: port, allowLAN: allowLAN)
        model.syncAppPreferencesToRuntime()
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
#endif
