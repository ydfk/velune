import SwiftUI

/// Clash Mi / Clash Verge Rev 风格核心设置页面（iOS 与 macOS 共用）：
/// 以全局核心设置为准直接覆盖订阅配置，变更后重新连接触发重新编译生效。
struct CoreSettingsView: View {
    @Bindable var model: VeluneAppModel
    @State private var confirmingReset = false
    @State private var runtimeViewer: YAMLPreviewPayload?
    @State private var loadingRuntimeYAML = false
    @State private var runtimeYAMLError: String?

    @State private var fakeIPRangeText = ""
    @State private var defaultNSText = ""
    @State private var nameserverText = ""
    @State private var fallbackNSText = ""
    @State private var fakeIPFilterText = ""
    @State private var dnsTextSavedNotice: String?

    var body: some View {
        Form {
            if model.coreSettingsDirtyForActiveSession && model.tunnel.canDisconnect {
                Section {
                    VStack(alignment: .leading, spacing: 8) {
                        Label("核心设置已更改，重新连接后生效", systemImage: "arrow.triangle.2.circlepath")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.orange)
                        Button {
                            Task { await model.reconnectToApplyCoreSettings() }
                        } label: {
                            Label("重新连接以应用", systemImage: "power")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(Color("VeluneAccent"))
                        .disabled(!model.canToggleTunnel)
                        .accessibilityIdentifier("core-settings-reconnect")
                    }
                    .padding(.vertical, 2)
                }
            }

            #if os(macOS)
            MacProxyPortSettingsSection(model: model)
            macTunSettingsSection
            #endif
            generalNetworkSection
            dnsOverrideSection
            snifferSection
            dataAndConfigSection

            Section {
                Button("重置为默认", role: .destructive) {
                    confirmingReset = true
                }
                .accessibilityIdentifier("core-settings-reset")
            }
        }
        .formStyle(.grouped)
        .navigationTitle("核心设置")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button("重置") { confirmingReset = true }
            }
        }
        .onAppear { syncEditableTexts() }
        .alert("重置核心设置？", isPresented: $confirmingReset) {
            Button("取消", role: .cancel) {}
            Button("重置为默认", role: .destructive) {
                Task {
                    await model.resetCoreSettings()
                    syncEditableTexts()
                    dnsTextSavedNotice = nil
                }
            }
        } message: {
            Text("将恢复全部默认核心覆写（IPv6 禁用、日志 warning、Unified Delay 与 TCP 并发启用、强制 Fake-IP、全局指纹 Chrome、域名嗅探启用且不覆盖目标地址）。重新连接后生效。")
        }
        .sheet(item: $runtimeViewer) { payload in
            #if os(macOS)
            YAMLViewerSheet(
                title: payload.title,
                notice: payload.notice,
                content: payload.content,
                onRevealInFinder: (model.tunnel.activeIdentity?.profileID ?? model.selectedID).map { targetID in
                    {
                        if let error = await model.revealReadOnlyRuntimeConfigInFinder(for: targetID) {
                            runtimeYAMLError = error
                        }
                    }
                }
            )
            #else
            YAMLViewerSheet(title: payload.title, notice: payload.notice, content: payload.content)
            #endif
        }
    }

    // MARK: - 常规与网络

    private var generalNetworkSection: some View {
        Section {
            Picker("IPv6", selection: binding(\.ipv6)) {
                ForEach(CoreOverrideToggle.allCases) { Text($0.title).tag($0) }
            }
            .accessibilityIdentifier("core-settings-ipv6")

            Picker("日志等级", selection: binding(\.logLevel)) {
                ForEach(CoreLogLevelOverride.allCases) { Text($0.title).tag($0) }
            }

            Picker("Unified Delay", selection: binding(\.unifiedDelay)) {
                ForEach(CoreOverrideToggle.allCases) { Text($0.title).tag($0) }
            }

            Picker("TCP 并发握手", selection: binding(\.tcpConcurrent)) {
                ForEach(CoreOverrideToggle.allCases) { Text($0.title).tag($0) }
            }

            Picker("TCP 保活间隔", selection: keepAliveBinding) {
                ForEach(CoreSettings.keepAlivePresets, id: \.seconds) { preset in
                    Text(preset.title).tag(preset.seconds)
                }
                if !CoreSettings.keepAlivePresets.contains(where: { $0.seconds == model.coreSettings.clampedKeepAliveIntervalSeconds }) {
                    Text("\(model.coreSettings.clampedKeepAliveIntervalSeconds) 秒")
                        .tag(model.coreSettings.clampedKeepAliveIntervalSeconds)
                }
            }

            Picker("TCP 保活空闲", selection: keepAliveIdleBinding) {
                ForEach(CoreSettings.keepAliveIdlePresets, id: \.seconds) { preset in
                    Text(preset.title).tag(preset.seconds)
                }
                if !CoreSettings.keepAliveIdlePresets.contains(where: { $0.seconds == model.coreSettings.clampedKeepAliveIdleSeconds }) {
                    Text("\(model.coreSettings.clampedKeepAliveIdleSeconds) 秒")
                        .tag(model.coreSettings.clampedKeepAliveIdleSeconds)
                }
            }

            Picker("全局 TLS 指纹", selection: binding(\.globalClientFingerprint)) {
                ForEach(CoreClientFingerprintOverride.allCases) { Text($0.title).tag($0) }
            }

            Picker("进程匹配模式", selection: binding(\.findProcessMode)) {
                ForEach(CoreFindProcessModeOverride.allCases) { Text($0.title).tag($0) }
            }

            Picker("Geo 数据格式", selection: binding(\.geodataMode)) {
                ForEach(CoreGeodataModeOverride.allCases) { Text($0.title).tag($0) }
            }

            Picker("Geo 加载器", selection: binding(\.geodataLoader)) {
                ForEach(CoreGeodataLoaderOverride.allCases) { Text($0.title).tag($0) }
            }
        } header: {
            Text("常规与网络")
        } footer: {
            Text("除选为「跟随配置」外，以上选项会在编译运行配置时直接覆盖订阅中的同名字段。IPv6 默认禁用，可避免无 IPv6 路由环境下的大量连接失败。")
        }
    }

    // MARK: - DNS 覆写

    private var dnsOverrideSection: some View {
        Section {
            Toggle("启用 DNS 覆写", isOn: binding(\.dnsOverrideEnabled))
                .accessibilityIdentifier("core-settings-dns-override")

            if model.coreSettings.dnsOverrideEnabled {
                Picker("DNS 增强模式", selection: binding(\.dnsEnhancedMode)) {
                    ForEach(CoreDNSModeOverride.allCases) { Text($0.title).tag($0) }
                }

                if model.coreSettings.dnsEnhancedMode == .fakeIP || model.coreSettings.dnsEnhancedMode == .autoFakeIP {
                    LabeledContent("Fake-IP 网段") {
                        TextField("", text: $fakeIPRangeText, prompt: Text("198.18.0.1/16"))
                            .labelsHidden()
                            .textFieldStyle(.roundedBorder)
                            .multilineTextAlignment(.trailing)
                            .font(.body.monospaced())
                            #if os(iOS)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            #endif
                            .frame(maxWidth: 180)
                    }
                }

                Picker("使用 Hosts", selection: binding(\.dnsUseHosts)) {
                    ForEach(CoreOverrideToggle.allCases) { Text($0.title).tag($0) }
                }

                Picker("使用系统 Hosts", selection: binding(\.dnsUseSystemHosts)) {
                    ForEach(CoreOverrideToggle.allCases) { Text($0.title).tag($0) }
                }

                Picker("DNS 遵循规则（respect-rules）", selection: binding(\.dnsRespectRules)) {
                    ForEach(CoreOverrideToggle.allCases) { Text($0.title).tag($0) }
                }

                Picker("DoH 优先 HTTP/3（prefer-h3）", selection: binding(\.dnsPreferH3)) {
                    ForEach(CoreOverrideToggle.allCases) { Text($0.title).tag($0) }
                }

                Picker("DNS 缓存算法", selection: binding(\.dnsCacheAlgorithm)) {
                    ForEach(CoreDNSCacheAlgorithmOverride.allCases) { Text($0.title).tag($0) }
                }

                Toggle("覆盖上游 DNS 服务器", isOn: binding(\.overrideNameservers))

                if model.coreSettings.overrideNameservers {
                    multilineField(title: "引导 DNS（default-nameserver，每行一条）", text: $defaultNSText, placeholder: "223.5.5.5\n119.29.29.29")
                    multilineField(title: "主 DNS（nameserver，每行一条）", text: $nameserverText, placeholder: "https://doh.pub/dns-query\nhttps://dns.alidns.com/dns-query")
                    multilineField(title: "备用 DNS（fallback，可选）", text: $fallbackNSText, placeholder: "留空则保留或不使用")
                }

                multilineField(title: "追加 Fake-IP 过滤域名（每行一条）", text: $fakeIPFilterText, placeholder: "+.lan\n+.local")

                HStack {
                    Button("保存 DNS 文本项") {
                        saveDNSTextFields()
                    }
                    .buttonStyle(.bordered)
                    if let dnsTextSavedNotice {
                        Text(dnsTextSavedNotice)
                            .font(.caption)
                            .foregroundStyle(Color("VeluneAccent"))
                    }
                }
            }
        } header: {
            Text("DNS 覆写")
        } footer: {
            Text("TUN 模式下全部 DNS 覆写均生效；macOS 系统代理模式下若配置包含 dns 段或启用「覆盖上游 DNS 服务器」则同样生效。修改文本框后请点击「保存 DNS 文本项」。")
        }
    }

    // MARK: - 域名嗅探（Sniffer）

    private var snifferSection: some View {
        Section {
            Picker("域名嗅探（Sniffer）", selection: binding(\.sniffer)) {
                ForEach(CoreOverrideToggle.allCases) { Text($0.title).tag($0) }
            }

            if model.coreSettings.sniffer != .disabled {
                Picker("强制 DNS 映射", selection: binding(\.snifferForceDNSMapping)) {
                    ForEach(CoreOverrideToggle.allCases) { Text($0.title).tag($0) }
                }

                Picker("解析纯 IP 流量", selection: binding(\.snifferParsePureIP)) {
                    ForEach(CoreOverrideToggle.allCases) { Text($0.title).tag($0) }
                }

                Picker("嗅探覆盖目标地址", selection: binding(\.snifferOverrideDestination)) {
                    ForEach(CoreOverrideToggle.allCases) { Text($0.title).tag($0) }
                }

                Toggle("嗅探 HTTP", isOn: binding(\.snifferHTTP))
                Toggle("嗅探 TLS", isOn: binding(\.snifferTLS))
                Toggle("嗅探 QUIC", isOn: binding(\.snifferQUIC))
            }
        } header: {
            Text("域名嗅探（Sniffer）")
        } footer: {
            Text("「嗅探覆盖目标地址」默认禁用，可在匹配域名分流规则的同时避免改写国内 HTTPDNS CDN 的目标 IP。")
        }
    }

    // MARK: - 数据与运行配置

    private var dataAndConfigSection: some View {
        Section {
            NavigationLink {
                GeoDatabaseSettingsView(model: model)
            } label: {
                Label("Geo 数据库", systemImage: "globe.asia.australia")
            }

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
            .disabled(loadingRuntimeYAML || (model.tunnel.activeIdentity?.profileID ?? model.selectedID) == nil)

            #if os(macOS)
            Button {
                Task { await revealRuntimeYAML() }
            } label: {
                Label("打开只读配置目录（访达）", systemImage: "folder")
            }
            .disabled((model.tunnel.activeIdentity?.profileID ?? model.selectedID) == nil)
            #endif

            if let runtimeYAMLError {
                Text(runtimeYAMLError)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        } header: {
            Text("数据与运行配置")
        } footer: {
            #if os(macOS)
            Text("「打开只读配置目录」会生成已加锁的只读 YAML 副本并在访达中选中，不会暴露或影响受校验保护的内部运行快照。")
            #endif
        }
    }

    // MARK: - 辅助控件与绑定

    private func multilineField(title: String, text: Binding<String>, placeholder: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
            ZStack(alignment: .topLeading) {
                if text.wrappedValue.isEmpty {
                    Text(placeholder)
                        .font(.caption.monospaced())
                        .foregroundStyle(.tertiary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 6)
                }
                TextEditor(text: text)
                    .font(.caption.monospaced())
                    .frame(minHeight: 54, maxHeight: 110)
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    #endif
                    .scrollContentBackground(.hidden)
                    .background(Color.primary.opacity(0.04), in: .rect(cornerRadius: 8, style: .continuous))
            }
        }
        .padding(.vertical, 2)
    }

    private func binding<Value: Equatable>(_ keyPath: WritableKeyPath<CoreSettings, Value>) -> Binding<Value> {
        Binding(
            get: { model.coreSettings[keyPath: keyPath] },
            set: { newValue in
                var updated = model.coreSettings
                guard updated[keyPath: keyPath] != newValue else { return }
                updated[keyPath: keyPath] = newValue
                Task { await model.updateCoreSettings(updated) }
            }
        )
    }

    private var keepAliveBinding: Binding<Int> {
        Binding(
            get: { model.coreSettings.clampedKeepAliveIntervalSeconds },
            set: { newValue in
                var updated = model.coreSettings
                guard updated.clampedKeepAliveIntervalSeconds != newValue else { return }
                updated.keepAliveIntervalSeconds = newValue
                Task { await model.updateCoreSettings(updated) }
            }
        )
    }

    private var keepAliveIdleBinding: Binding<Int> {
        Binding(
            get: { model.coreSettings.clampedKeepAliveIdleSeconds },
            set: { newValue in
                var updated = model.coreSettings
                guard updated.clampedKeepAliveIdleSeconds != newValue else { return }
                updated.keepAliveIdleSeconds = newValue
                Task { await model.updateCoreSettings(updated) }
            }
        )
    }

    private func syncEditableTexts() {
        let current = model.coreSettings
        fakeIPRangeText = current.normalizedFakeIPRange
        defaultNSText = current.defaultNameservers.joined(separator: "\n")
        nameserverText = current.nameservers.joined(separator: "\n")
        fallbackNSText = current.fallbackNameservers.joined(separator: "\n")
        fakeIPFilterText = current.customFakeIPFilter.joined(separator: "\n")
    }

    private func saveDNSTextFields() {
        var updated = model.coreSettings
        let trimmedRange = fakeIPRangeText.trimmingCharacters(in: .whitespacesAndNewlines)
        updated.fakeIPRange = trimmedRange.isEmpty ? CoreSettings.defaultFakeIPRange : trimmedRange
        updated.defaultNameservers = CoreSettings.parseMultiline(defaultNSText)
        updated.nameservers = CoreSettings.parseMultiline(nameserverText)
        updated.fallbackNameservers = CoreSettings.parseMultiline(fallbackNSText)
        updated.customFakeIPFilter = CoreSettings.parseMultiline(fakeIPFilterText)
        fakeIPRangeText = updated.normalizedFakeIPRange
        defaultNSText = updated.defaultNameservers.joined(separator: "\n")
        nameserverText = updated.nameservers.joined(separator: "\n")
        fallbackNSText = updated.fallbackNameservers.joined(separator: "\n")
        fakeIPFilterText = updated.customFakeIPFilter.joined(separator: "\n")
        dnsTextSavedNotice = "已保存"
        Task { await model.updateCoreSettings(updated) }
    }

    private func openRuntimeYAML() async {
        guard let targetID = model.tunnel.activeIdentity?.profileID ?? model.selectedID else {
            runtimeYAMLError = "请先选择一份配置。"
            return
        }
        loadingRuntimeYAML = true
        runtimeYAMLError = nil
        defer { loadingRuntimeYAML = false }
        switch await model.loadRuntimeYAML(for: targetID) {
        case .loaded(let text, let title, let notice):
            runtimeViewer = YAMLPreviewPayload(title: title, notice: notice, content: text)
        case .unavailable(let message):
            runtimeYAMLError = message
        }
    }

    #if os(macOS)
    private var macTunSettingsSection: some View {
        Section {
            Picker("TUN 协议栈", selection: prefBinding(\.tunStack)) {
                ForEach(MacTunStack.allCases) { stack in
                    Text(stack.title).tag(stack)
                }
            }

            Picker("MTU", selection: prefBinding(\.tunMTU)) {
                ForEach(AppPreferences.tunMTUPresets, id: \.self) { value in
                    Text("\(value)").tag(value)
                }
            }

            Toggle("严格路由（防 DNS / 流量泄漏）", isOn: prefBinding(\.tunStrictRoute))
            Toggle("TUN 模式下同时开启本地混合端口", isOn: prefBinding(\.tunEnableMixedPort))

            LabeledContent("TUN 服务状态", value: model.systemIntegration.tunDaemonStatusTitle)
            HStack(spacing: 10) {
                Button("注册/启用 TUN 服务") {
                    Task { await model.systemIntegration.registerTunDaemon() }
                }
                Button("打开登录项与扩展") {
                    model.systemIntegration.openLoginItemsSettings()
                }
            }
        } header: {
            Text("TUN 虚拟网卡")
        } footer: {
            Text("通过微澜内置的后台守护服务直接创建 macOS utun 虚拟网卡接管系统流量。修改参数后重新连接生效。")
        }
        .onAppear { model.systemIntegration.refresh() }
    }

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

    private func revealRuntimeYAML() async {
        guard let targetID = model.tunnel.activeIdentity?.profileID ?? model.selectedID else {
            runtimeYAMLError = "请先选择一份配置。"
            return
        }
        runtimeYAMLError = await model.revealReadOnlyRuntimeConfigInFinder(for: targetID)
    }
    #endif
}
