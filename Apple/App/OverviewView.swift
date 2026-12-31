import SwiftUI

struct VeluneOverviewView: View {
    @Bindable var model: VeluneAppModel
    @Environment(\.scenePhase) private var phase
    @State private var sample: ActivitySample?
    @State private var readFailed = false
    @State private var copiedDiagnostics = false
    @State private var runtimeViewer: YAMLPreviewPayload?
    @State private var loadingRuntimeYAML = false
    @State private var runtimeYAMLError: String?

    private var firstRun: Bool { model.profiles.isEmpty && model.nodes.session == nil && !model.tunnel.canDisconnect }
    private var liveID: UUID? {
        guard phase == .active, model.mainSection == .overview, !model.importPresented else { return nil }
        return model.nodes.session?.sessionID
    }

    var body: some View {
        #if os(macOS)
        MacOverviewView(model: model)
        #else
        GeometryReader { geometry in
            let wide = geometry.size.width >= 700
            ScrollView {
                if firstRun {
                    VStack(spacing: 18) {
                        ContentUnavailableView {
                            Label("欢迎使用微澜", systemImage: "water.waves")
                        } description: {
                            Text("导入订阅或本地配置文件后，选好节点即可连接。")
                        } actions: {
                            Button("添加配置", systemImage: "plus") { model.presentImport() }
                                .buttonStyle(.glassProminent)
                                .tint(Color("VeluneAccent"))
                                .accessibilityIdentifier("overview-connect")
                        }
                        ImportShortcuts(model: model)
                    }
                    .frame(maxWidth: 460)
                    .padding(wide ? 28 : 16)
                    .frame(maxWidth: .infinity, minHeight: max(geometry.size.height - 64, 340), alignment: .center)
                } else {
                    VStack(alignment: .leading, spacing: 12) {
                        TidePanel(model: model)

                        recoveryBanner

                        if wide {
                            HStack(alignment: .top, spacing: 12) {
                                RoutePanel(model: model)
                                activity
                            }
                        } else {
                            RoutePanel(model: model)
                            activity
                        }

                        if let notice = model.selectedReadiness?.report?.compatibilityNotice {
                            Label(notice, systemImage: "info.circle")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 4)
                        }
                        RunningLibraryNotice(state: model.runningLibraryState)

                        if model.iosUpdater.shouldShowOverviewBanner, let ota = model.iosUpdater.availableOTAUpdate {
                            HStack(spacing: 10) {
                                Image(systemName: "arrow.down.app.fill")
                                    .foregroundStyle(Color("VeluneAccent"))
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("发现 iOS 新版本 \(ota.versionLabel)")
                                        .font(.subheadline.weight(.medium))
                                    Text(ota.manifest.releaseNotes ?? "轻点安装唤起系统无线覆盖升级。")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(2)
                                }
                                Spacer(minLength: 4)
                                Link("安装", destination: ota.installURL)
                                    .font(.subheadline.weight(.semibold))
                                    .buttonStyle(.borderedProminent)
                                    .tint(Color("VeluneAccent"))
                                Button {
                                    model.iosUpdater.dismissBanner()
                                } label: {
                                    Image(systemName: "xmark")
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(.secondary)
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("忽略本次更新提示")
                            }
                            .padding(.vertical, 12)
                            .panelStyle()
                        } else if model.iosUpdater.shouldShowOverviewBanner, let release = model.iosUpdater.availableRelease {
                            HStack(spacing: 10) {
                                Image(systemName: "arrow.down.circle.fill")
                                    .foregroundStyle(Color("VeluneAccent"))
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("发现 iOS 新版本 \(release.versionLabel)")
                                        .font(.subheadline.weight(.medium))
                                    Text("前往 GitHub Releases 下载未签名 IPA。")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer(minLength: 4)
                                Link("查看", destination: release.htmlURL)
                                    .font(.subheadline.weight(.semibold))
                                    .buttonStyle(.bordered)
                                Button {
                                    model.iosUpdater.dismissBanner()
                                } label: {
                                    Image(systemName: "xmark")
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(.secondary)
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("忽略本次更新提示")
                            }
                            .padding(.vertical, 12)
                            .panelStyle()
                        }
                    }
                    .frame(maxWidth: 960)
                    .padding(.horizontal, wide ? 24 : 16)
                    .padding(.vertical, 12)
                    .frame(maxWidth: .infinity)
                }
            }
            .background(Color(uiColor: .systemGroupedBackground))
        }
        .veluneTopBarTitle("微澜")
        .toolbar {
            if !firstRun {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("导入配置", systemImage: "plus") { model.presentImport() }
                        .accessibilityIdentifier("import-profile")
                }
            }
        }
        .sheet(item: $runtimeViewer) { payload in
            YAMLViewerSheet(title: payload.title, notice: payload.notice, content: payload.content)
        }
        .task(id: liveID) {
            sample = nil
            readFailed = false
            guard let id = liveID, let session = model.nodes.session else { return }
            await model.nodes.reload()
            let request = CoreControlRequest(.connections, query: "", limit: 1)
            while !Task.isCancelled && liveID == id {
                do {
                    let reply = try await model.controlDriver.control(request, session: session)
                    try reply.validate(for: request)
                    guard let page = reply.connections else { throw TunnelMessageError.invalidMessage }
                    guard !Task.isCancelled, liveID == id else { return }
                    sample = ActivitySample(page: page, uptime: ProcessInfo.processInfo.systemUptime, previous: sample)
                    readFailed = false
                } catch {
                    guard !Task.isCancelled, liveID == id else { return }
                    sample = nil
                    readFailed = true
                }
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
            }
        }
        #endif
    }

    @ViewBuilder
    private var recoveryBanner: some View {
        #if os(macOS)
        if let pending = model.macDriver.pendingRecoveryLease, pending.pendingLeasePort != nil, !model.tunnel.canDisconnect {
            VStack(alignment: .leading, spacing: 10) {
                Label("检测到上次未恢复的系统代理设置", systemImage: "exclamationmark.triangle")
                    .font(.callout.weight(.medium))
                HStack(spacing: 12) {
                    Button("恢复系统代理") {
                        Task { await model.performRecoveryAction(.retryRestoreProxy) }
                    }
                    .buttonStyle(.borderedProminent)
                    Button("复制脱敏诊断") {
                        model.copySanitizedDiagnostics()
                        copiedDiagnostics = true
                    }
                    .buttonStyle(.bordered)
                }
            }
            .padding(.vertical, 12)
            .panelStyle()
        }
        #endif

        if model.coreSettingsDirtyForActiveSession && model.tunnel.canDisconnect {
            HStack(spacing: 10) {
                Label("核心设置已更改，重新连接后生效", systemImage: "arrow.triangle.2.circlepath")
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(.orange)
                Spacer(minLength: 6)
                Button("重新连接") {
                    Task { await model.reconnectToApplyCoreSettings() }
                }
                .buttonStyle(.borderedProminent)
                .tint(Color("VeluneAccent"))
                .controlSize(.small)
                .disabled(!model.canToggleTunnel)
            }
            .padding(.vertical, 10)
            .panelStyle()
        }

        if let message = model.tunnelFailureMessage {
            let detail = model.activeFailureDetail
            VStack(alignment: .leading, spacing: 10) {
                Label(message, systemImage: "exclamationmark.circle")
                    .font(.callout)
                    .textSelection(.enabled)
                HStack(spacing: 10) {
                    if let action = detail?.recoveryAction, let title = action.buttonTitle {
                        Button(title) {
                            Task { await model.performRecoveryAction(action) }
                        }
                        .buttonStyle(.borderedProminent)
                    }
                    Button(copiedDiagnostics ? "已复制诊断" : "复制脱敏诊断") {
                        model.copySanitizedDiagnostics()
                        copiedDiagnostics = true
                    }
                    .buttonStyle(.bordered)
                }
                if let detail {
                    DisclosureGroup("技术详情") {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("阶段：\(detail.stage.title) (\(detail.stage.rawValue))")
                            if let domain = detail.errorDomain, let code = detail.errorCode {
                                Text("错误：\(domain) (\(code))")
                            }
                            if let code = detail.detailCode {
                                Text("子码：\(code)")
                            }
                        }
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                    }
                    .font(.caption)
                }
            }
            .padding(.vertical, 14)
            .panelStyle()
        }
    }

    private var activity: some View {
        VStack(spacing: 0) {
            if model.nodes.session != nil {
                HStack(spacing: 8) {
                    metric("下载", "arrow.down", sample?.downRate)
                    Divider()
                    metric("上传", "arrow.up", sample?.upRate)
                }.padding(.vertical, 10)
                if readFailed {
                    Text("暂时无法读取流量，正在重试。").font(.footnote).foregroundStyle(.secondary).padding(.bottom, 8)
                }
                Divider()
            }
            NavigationLink {
                ConnectionListView(controller: model.connections, simulationNotice: model.connectionSimulationNotice)
            } label: {
                PanelRow("活跃连接", symbol: "arrow.left.arrow.right", value: sample?.count.formatted())
            }.accessibilityIdentifier("active-connections-link")
            Divider()
            NavigationLink {
                SiteConnectivityView(model: model)
            } label: {
                PanelRow("访问测试", symbol: "speedometer", value: model.siteConnectivity.compactSummary)
            }.accessibilityIdentifier("overview-site-connectivity-link")
            Divider()
            Button {
                Task { await openRuntimeYAML() }
            } label: {
                HStack(alignment: .center, spacing: 10) {
                    Image(systemName: "doc.text")
                        .foregroundStyle(.tint)
                        .frame(width: 22, alignment: .center)
                        .accessibilityHidden(true)
                    Text("当前运行配置")
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if loadingRuntimeYAML {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: "chevron.right")
                            .font(.caption.bold())
                            .foregroundStyle(.tertiary)
                    }
                }
                .padding(.vertical, 10)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .disabled(loadingRuntimeYAML || (model.tunnel.activeIdentity?.profileID ?? model.selectedID) == nil)
            .accessibilityIdentifier("overview-runtime-yaml")
            Divider()
            NavigationLink {
                CoreSettingsView(model: model)
            } label: {
                PanelRow(
                    "核心设置",
                    symbol: "slider.horizontal.3",
                    value: model.coreSettingsDirtyForActiveSession && model.tunnel.canDisconnect
                        ? "待重连生效"
                        : model.coreSettings.summaryText
                )
            }
            .accessibilityIdentifier("overview-core-settings-link")
            if let runtimeYAMLError {
                Text(runtimeYAMLError)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.bottom, 8)
            }
            // 按当前产品需求暂时屏蔽「运行规则」入口，保留底层规则浏览页面与控制器以便后续恢复。
            if Self.runtimeRulesEntryEnabled {
                Divider()
                NavigationLink {
                    RuleBrowserView(driver: model.controlDriver, report: model.nodes.session, simulationNotice: model.ruleSimulationNotice)
                } label: {
                    PanelRow("运行规则", symbol: "list.bullet.rectangle")
                }.accessibilityIdentifier("runtime-rules-link")
            }
        }
        .panelStyle()
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private static let runtimeRulesEntryEnabled = false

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

    private func metric(_ name: String, _ symbol: String, _ rate: Int64?) -> some View {
        VStack(spacing: 4) {
            Label(name, systemImage: symbol).font(.caption).foregroundStyle(.secondary)
            Text(rate.map { $0.formatted(.byteCount(style: .file)) + "/s" } ?? "—")
                .font(.headline).monospacedDigit().minimumScaleFactor(0.75)
        }.frame(maxWidth: .infinity)
    }
}

struct ImportShortcuts: View {
    @Bindable var model: VeluneAppModel

    var body: some View {
        VStack(spacing: 0) {
            Button { model.presentImport(.subscription) } label: {
                PanelRow("粘贴订阅链接或扫码", symbol: "qrcode.viewfinder")
            }.accessibilityIdentifier("import-profile")
            Divider()
            Button { model.presentImport(.file) } label: {
                PanelRow("选择本地配置文件", symbol: "doc")
            }.accessibilityIdentifier("start-file-import")
            Divider()
            Button { model.presentImport(.nodes) } label: {
                PanelRow("粘贴节点链接", symbol: "link")
            }.accessibilityIdentifier("start-node-import")
        }
        .panelStyle()
    }
}

struct PanelRow: View {
    @ScaledMetric(relativeTo: .body) private var iconWidth = 22
    let title: String
    let symbol: String
    var value: String?
    init(_ title: String, symbol: String, value: String? = nil) {
        self.title = title
        self.symbol = symbol
        self.value = value
    }
    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            Image(systemName: symbol).foregroundStyle(.tint).frame(width: iconWidth, alignment: .center).accessibilityHidden(true)
            Text(title)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            if let value { Text(value).foregroundStyle(.secondary).monospacedDigit().lineLimit(1) }
            Image(systemName: "chevron.right").font(.caption.bold()).foregroundStyle(.tertiary)
        }.padding(.vertical, 10).frame(minHeight: 44).contentShape(Rectangle())
    }
}

extension View {
    func panelStyle() -> some View {
        self.buttonStyle(.plain).padding(.horizontal, 14).frame(maxWidth: .infinity)
            .background(.background, in: .rect(cornerRadius: 16, style: .continuous))
            .overlay { RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(.primary.opacity(0.07)).allowsHitTesting(false) }
    }
}
