#if os(macOS)
import Charts
import SwiftUI

/// macOS 桌面概览仪表盘：充分利用宽屏空间，顶部状态/接入/开关同行，下方实时流量图表与卡片网格。
struct MacOverviewView: View {
    @Bindable var model: VeluneAppModel
    @State private var copiedDiagnostics = false
    @State private var quickURL = ""
    @State private var runtimeViewer: YAMLPreviewPayload?
    @State private var loadingRuntimeYAML = false
    @State private var runtimeYAMLError: String?
    @State private var activatingTunService = false

    /// 按当前需求暂时屏蔽「运行规则」快捷入口，保留规则模块代码便于后续恢复。
    private static let runtimeRulesEntryEnabled = false

    private var firstRun: Bool { model.profiles.isEmpty && model.nodes.session == nil && !model.tunnel.canDisconnect }
    private var monitor: TrafficMonitor { model.trafficMonitor }

    var body: some View {
        ScrollView {
            if firstRun {
                firstRunView
            } else {
                dashboardView
            }
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .navigationTitle("概览")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button("导入配置", systemImage: "plus") { model.presentImport() }
                    .accessibilityIdentifier("import-profile")
            }
        }
        .task(id: model.nodes.session?.sessionID) {
            if model.nodes.session != nil {
                await model.nodes.reload()
            }
        }
        .onAppear { model.systemIntegration.refresh() }
        .onChange(of: model.macDriver.tunEnabled) { _, _ in model.systemIntegration.refresh() }
        .sheet(item: $runtimeViewer) { payload in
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
        }
    }

    private var firstRunView: some View {
        VStack(spacing: 24) {
            VStack(spacing: 8) {
                VeluneLogoMark()
                    .fill(Color("VeluneAccent"))
                    .frame(width: 58, height: 34)
                    .accessibilityHidden(true)
                Text("欢迎使用微澜")
                    .font(.title.weight(.semibold))
                Text("输入订阅链接或导入本地配置文件，选好节点后即可启用系统代理或 TUN。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }

            HStack(spacing: 10) {
                TextField("粘贴 HTTPS 订阅链接快速导入…", text: $quickURL)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { submitQuickSubscription() }
                Button("导入") { submitQuickSubscription() }
                    .buttonStyle(.borderedProminent)
                    .tint(Color("VeluneAccent"))
                    .disabled((try? SubscriptionAddress.parse(quickURL.trimmingCharacters(in: .whitespacesAndNewlines))) == nil || model.isBusy)
                    .accessibilityIdentifier("overview-connect")
            }
            .frame(maxWidth: 620)

            LazyVGrid(columns: [GridItem(.adaptive(minimum: 180), spacing: 14)], spacing: 14) {
                quickImportCard("订阅链接", subtitle: "从 HTTPS URL 或二维码导入", symbol: "qrcode.viewfinder", entry: .subscription)
                quickImportCard("本地文件", subtitle: "导入 YAML / YML 配置文件", symbol: "doc", entry: .file)
                quickImportCard("节点链接", subtitle: "粘贴单条或多条节点 URI", symbol: "link", entry: .nodes)
            }
            .frame(maxWidth: 620)
        }
        .padding(40)
        .frame(maxWidth: .infinity, minHeight: 460)
    }

    private func quickImportCard(_ title: String, subtitle: String, symbol: String, entry: ImportEntry) -> some View {
        Button { model.presentImport(entry) } label: {
            VStack(alignment: .leading, spacing: 8) {
                Image(systemName: symbol)
                    .font(.title3)
                    .foregroundStyle(Color("VeluneAccent"))
                Text(title).font(.headline)
                Text(subtitle).font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.leading)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(14)
            .background(.background, in: .rect(cornerRadius: 12, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(.primary.opacity(0.08))
                    .allowsHitTesting(false)
            }
        }
        .buttonStyle(.plain)
    }

    private var dashboardView: some View {
        VStack(alignment: .leading, spacing: 16) {
            heroControlBar
            alertBanners

            // 第 2 层：高频日常操作双列等高（配置与分流节点）
            HStack(alignment: .top, spacing: 16) {
                activeProfileCard
                routingCard
            }
            .fixedSize(horizontal: false, vertical: true)

            // 第 3 层：实时流量与网络活动通栏（避免高图表挤压相邻卡片）
            trafficCard

            // 第 4 层：运行配置与环境通栏摘要（核心设置独立于侧边栏菜单，此处不重复放置）
            runtimeSummaryCard

            RunningLibraryNotice(state: model.runningLibraryState)
        }
        .padding(20)
        .frame(maxWidth: 1280, alignment: .leading)
        .frame(maxWidth: .infinity, alignment: .top)
    }

    private var heroControlBar: some View {
        HStack(alignment: .center, spacing: 16) {
            HStack(spacing: 12) {
                Image(systemName: statusSymbol)
                    .font(.system(size: 28))
                    .foregroundStyle(statusColor)
                VStack(alignment: .leading, spacing: 3) {
                    Text(statusTitle)
                        .font(.title3.weight(.semibold))
                    if let subtitle = statusSubtitle {
                        Text(subtitle)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            Spacer(minLength: 16)

            if let progress = model.preparationProgress {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text(progress.title).font(.caption).foregroundStyle(.secondary)
                }
            }

            HStack(spacing: 8) {
                accessModeChip(
                    title: "系统代理",
                    symbol: "globe",
                    isOn: model.macDriver.isCoreRunning ? model.macDriver.isSystemProxyActive : model.macDriver.systemProxyEnabled,
                    isDisabled: model.macDriver.isTogglingAccessMode
                ) {
                    let next = !(model.macDriver.isCoreRunning ? model.macDriver.isSystemProxyActive : model.macDriver.systemProxyEnabled)
                    Task { await model.setMacSystemProxyEnabled(next) }
                }

                if MacProxyDriver.isTunDaemonEmbedded {
                    accessModeChip(
                        title: "TUN",
                        symbol: "network",
                        isOn: model.macDriver.isCoreRunning ? model.macDriver.isTunActive : model.macDriver.tunEnabled,
                        isDisabled: model.macDriver.isTogglingAccessMode
                    ) {
                        let next = !(model.macDriver.isCoreRunning ? model.macDriver.isTunActive : model.macDriver.tunEnabled)
                        Task { await model.setMacTunEnabled(next) }
                    }
                }
            }

            if model.macDriver.isTogglingAccessMode {
                ProgressView().controlSize(.small)
            }

            Button {
                model.changeTunnel(enabled: !model.tunnel.canDisconnect)
            } label: {
                Label(primaryButtonTitle, systemImage: primaryButtonSymbol)
                    .frame(minWidth: 88)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .tint(model.tunnel.canDisconnect && model.tunnel.phase == .connected ? .secondary : Color("VeluneAccent"))
            .disabled(!model.canToggleTunnel)
            .accessibilityIdentifier("overview-connect")
        }
        .padding(18)
        .background(.background, in: .rect(cornerRadius: 12, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(.primary.opacity(0.08))
                .allowsHitTesting(false)
        }
    }

    private func accessModeChip(
        title: String,
        symbol: String,
        isOn: Bool,
        isDisabled: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: isOn ? "checkmark.circle.fill" : symbol)
                    .font(.caption.weight(.semibold))
                Text(title)
                    .font(.callout.weight(.medium))
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .foregroundStyle(isOn ? Color("VeluneAccent") : .secondary)
            .background(
                isOn ? Color("VeluneAccent").opacity(0.14) : Color.primary.opacity(0.05),
                in: .rect(cornerRadius: 8, style: .continuous)
            )
            .overlay {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(isOn ? Color("VeluneAccent").opacity(0.45) : Color.primary.opacity(0.1))
                    .allowsHitTesting(false)
            }
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
        .help(model.macDriver.isCoreRunning ? "运行中可直接开关\(title)，代理核心保持运行" : "切换启动时是否启用\(title)")
    }

    private var shouldShowTunSetupBanner: Bool {
        model.macDriver.tunEnabled && !model.macDriver.isTunActive && model.systemIntegration.tunDaemonStatus != .enabled
    }

    private var isRunningFromApplications: Bool {
        let path = Bundle.main.bundleURL.standardizedFileURL.path
        let userApps = (NSHomeDirectory() as NSString).appendingPathComponent("Applications") + "/"
        return path.hasPrefix("/Applications/") || path.hasPrefix(userApps)
    }

    @ViewBuilder
    private var alertBanners: some View {
        if shouldShowTunSetupBanner {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: model.systemIntegration.tunDaemonStatus == .requiresApproval ? "lock.shield.fill" : "wrench.and.screwdriver.fill")
                        .foregroundStyle(Color("VeluneAccent"))
                        .padding(.top, 2)
                    VStack(alignment: .leading, spacing: 4) {
                        if model.systemIntegration.tunDaemonStatus == .requiresApproval {
                            Text("还需一步：在系统设置中开启「微澜」后台服务")
                                .font(.callout.weight(.semibold))
                            Text("1. 点击下方「打开「登录项与扩展」」  →  2. 打开「微澜」后台运行开关，返回本页后将自动连接 TUN。")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        } else if !isRunningFromApplications {
                            Text("请先将微澜移入「应用程序」再启用 TUN 模式")
                                .font(.callout.weight(.semibold))
                            Text("macOS 要求后台 TUN 服务必须从 /Applications/Velune.app 启动注册。")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        } else {
                            Text("启用 TUN 模式需先安装并启动微澜后台服务（首次仅需一次）")
                                .font(.callout.weight(.semibold))
                            Text("点击下方按钮将自动注册后台服务并在就绪后连接 TUN；若系统要求确认，请按本页提示一步完成。")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        if let notice = model.systemIntegration.lastNotice {
                            Text(notice)
                                .font(.caption)
                                .foregroundStyle(.orange)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }

                HStack(spacing: 10) {
                    if model.systemIntegration.tunDaemonStatus == .requiresApproval {
                        Button("打开「登录项与扩展」") {
                            model.macDriver.showApproval()
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(Color("VeluneAccent"))
                        Button("我已开启，立即连接") {
                            Task {
                                activatingTunService = true
                                defer { activatingTunService = false }
                                await model.prepareAndActivateTunService(connectWhenReady: true)
                            }
                        }
                        .buttonStyle(.bordered)
                        .disabled(activatingTunService)
                    } else {
                        Button {
                            Task {
                                activatingTunService = true
                                defer { activatingTunService = false }
                                await model.prepareAndActivateTunService(connectWhenReady: true)
                            }
                        } label: {
                            if activatingTunService {
                                HStack(spacing: 6) {
                                    ProgressView().controlSize(.small)
                                    Text("正在安装…")
                                }
                            } else {
                                Text("一键安装并启动 TUN 服务")
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(Color("VeluneAccent"))
                        .disabled(activatingTunService || !isRunningFromApplications)
                        Button("打开「登录项与扩展」") {
                            model.systemIntegration.openLoginItemsSettings()
                        }
                        .buttonStyle(.bordered)
                    }
                }
            }
            .padding(14)
            .background(Color("VeluneAccent").opacity(0.08), in: .rect(cornerRadius: 12, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Color("VeluneAccent").opacity(0.28))
                    .allowsHitTesting(false)
            }
        }

        if let pending = model.macDriver.pendingRecoveryLease, pending.pendingLeasePort != nil, !model.tunnel.canDisconnect {
            HStack(spacing: 12) {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                Text("检测到上次未恢复的系统代理设置").font(.callout.weight(.medium))
                Spacer()
                Button("恢复系统代理") { Task { await model.performRecoveryAction(.retryRestoreProxy) } }
                    .buttonStyle(.borderedProminent)
                Button(copiedDiagnostics ? "已复制诊断" : "复制脱敏诊断") {
                    model.copySanitizedDiagnostics(); copiedDiagnostics = true
                }.buttonStyle(.bordered)
            }
            .padding(14)
            .background(Color.orange.opacity(0.08), in: .rect(cornerRadius: 12, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Color.orange.opacity(0.28))
                    .allowsHitTesting(false)
            }
        }

        if model.coreSettingsDirtyForActiveSession && model.tunnel.canDisconnect {
            HStack(spacing: 12) {
                Image(systemName: "arrow.triangle.2.circlepath").foregroundStyle(.orange)
                Text("核心设置已更改，重新连接后生效").font(.callout.weight(.medium))
                Spacer()
                Button("重新连接以应用") {
                    Task { await model.reconnectToApplyCoreSettings() }
                }
                .buttonStyle(.borderedProminent)
                .tint(Color("VeluneAccent"))
                .disabled(!model.canToggleTunnel)
            }
            .padding(14)
            .background(Color.orange.opacity(0.08), in: .rect(cornerRadius: 12, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Color.orange.opacity(0.28))
                    .allowsHitTesting(false)
            }
        }

        if let message = model.tunnelFailureMessage,
           !(shouldShowTunSetupBanner && model.activeFailureDetail?.kind == "approvalRequired") {
            let detail = model.activeFailureDetail
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.orange).padding(.top, 2)
                    Text(message).font(.callout).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                    if let action = detail?.recoveryAction, let title = action.buttonTitle {
                        Button(title) { Task { await model.performRecoveryAction(action) } }
                            .buttonStyle(.borderedProminent)
                    }
                    Button(copiedDiagnostics ? "已复制诊断" : "复制脱敏诊断") {
                        model.copySanitizedDiagnostics(); copiedDiagnostics = true
                    }.buttonStyle(.bordered)
                }
                if let detail {
                    DisclosureGroup("技术详情") {
                        HStack(spacing: 18) {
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
                        .padding(.top, 4)
                    }
                    .font(.caption)
                }
            }
            .padding(14)
            .background(.background, in: .rect(cornerRadius: 12, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Color.orange.opacity(0.32))
                    .allowsHitTesting(false)
            }
        }
    }

    private var routingCard: some View {
        desktopCard(title: "分流与当前节点", symbol: "network", actionTitle: "切换节点") {
            model.mainSection = .nodes
        } content: {
            if let sessionMode = model.nodes.session != nil ? model.nodes.mode : nil {
                Picker("分流模式", selection: Binding(get: { sessionMode }, set: { value in
                    Task { await model.nodes.setMode(value) }
                })) {
                    ForEach(ProxyMode.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .disabled(model.nodes.mutating || model.nodes.loading)
                .accessibilityIdentifier("overview-mode")

                Divider()

                if sessionMode == .direct {
                    Label("直连模式下流量不经过代理节点。", systemImage: "arrow.right")
                        .font(.callout).foregroundStyle(.secondary)
                } else if let group = primaryLiveGroup(global: sessionMode == .global) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(group.name).font(.caption).foregroundStyle(.secondary)
                        Text(group.selected.isEmpty ? group.typeTitle : group.selected)
                            .font(.headline).lineLimit(2)
                        Text("\(group.typeTitle) · \(group.memberCount) 个成员")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                } else {
                    Text("请在节点页查看策略组。").font(.callout).foregroundStyle(.secondary)
                }
            } else if let prepared = matchingPrepared, let catalog = prepared.catalog {
                let selection = model.preselection
                let ready = selection.profileID == prepared.snapshot.profileID && !selection.stale
                let mode = (ready ? (selection.pending?.mode ?? selection.preferences?.mode) : nil)
                    ?? ProxyMode(rawValue: catalog.mode) ?? .rule

                Picker("预选分流模式", selection: Binding(get: { mode }, set: { value in
                    Task { await selection.queueMode(value) }
                })) {
                    ForEach(ProxyMode.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .disabled(!ready || !selection.canQueue || model.isBusy)
                .accessibilityIdentifier("preselect-mode")

                Divider()

                if mode == .direct {
                    Label("直连模式下流量不经过代理节点。", systemImage: "arrow.right")
                        .font(.callout).foregroundStyle(.secondary)
                } else if let group = primaryCatalogGroup(catalog, global: mode == .global) {
                    let queued = ready ? selection.pending?.selections[group.name]?.node : nil
                    let previous = ready ? selection.preferences?.choices[group.name] : nil
                    let recent = group.members.first { $0.name == previous }?.name
                    VStack(alignment: .leading, spacing: 4) {
                        Text(group.name).font(.caption).foregroundStyle(.secondary)
                        Text(queued ?? recent ?? group.defaultSelection)
                            .font(.headline).lineLimit(2)
                        Text(queued != nil ? "已预选" : (recent != nil ? "上次使用" : "配置默认"))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            } else if model.offlineCatalog.loading {
                ProgressView("正在读取节点目录…").controlSize(.small)
            } else {
                Text("连接或读取节点后可在此快捷查看当前策略。").font(.callout).foregroundStyle(.secondary)
            }
        }
    }

    private var trafficCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center, spacing: 10) {
                Label("流量统计与网络活动", systemImage: "chart.xyaxis.line")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Button("活跃连接", systemImage: "arrow.left.arrow.right") { model.mainSection = .connections }
                    .buttonStyle(.bordered).controlSize(.small)
                Button("访问测试", systemImage: "speedometer") { model.mainSection = .connectivity }
                    .buttonStyle(.bordered).controlSize(.small)
                Button {
                    Task { await openRuntimeYAML() }
                } label: {
                    if loadingRuntimeYAML {
                        ProgressView().controlSize(.small)
                    } else {
                        Label("运行配置", systemImage: "doc.text")
                    }
                }
                .buttonStyle(.bordered).controlSize(.small)
                .disabled(loadingRuntimeYAML || (model.tunnel.activeIdentity?.profileID ?? model.selectedID) == nil)
                if Self.runtimeRulesEntryEnabled {
                    Button("运行规则", systemImage: "list.bullet.rectangle") { model.mainSection = .rules }
                        .buttonStyle(.bordered).controlSize(.small)
                }
                Button("日志与诊断", systemImage: "text.alignleft") { model.mainSection = .logs }
                    .buttonStyle(.bordered).controlSize(.small)
            }

            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 12), count: 6), spacing: 10) {
                statTile(title: "下载速率", value: model.tunnel.canDisconnect ? monitor.currentDownRate.formatted(.byteCount(style: .file)) + "/s" : "—")
                statTile(title: "上传速率", value: model.tunnel.canDisconnect ? monitor.currentUpRate.formatted(.byteCount(style: .file)) + "/s" : "—")
                statTile(title: "活跃连接", value: model.tunnel.canDisconnect ? monitor.activeConnections.formatted() : "—")
                statTile(title: "累计下载", value: model.tunnel.canDisconnect ? monitor.totalDownload.formatted(.byteCount(style: .file)) : "—")
                statTile(title: "累计上传", value: model.tunnel.canDisconnect ? monitor.totalUpload.formatted(.byteCount(style: .file)) : "—")
                statTile(title: "内核内存", value: monitor.memoryBytes.map { Int64(clamping: $0).formatted(.byteCount(style: .memory)) } ?? "—")
            }

            Divider()

            if model.tunnel.canDisconnect && monitor.points.count >= 2 {
                Chart {
                    ForEach(monitor.points) { point in
                        AreaMark(
                            x: .value("时间", point.timestamp),
                            y: .value("下载", Double(point.downRate) / 1024.0)
                        )
                        .foregroundStyle(by: .value("方向", "下载"))
                        .opacity(0.18)
                        LineMark(
                            x: .value("时间", point.timestamp),
                            y: .value("下载", Double(point.downRate) / 1024.0)
                        )
                        .foregroundStyle(by: .value("方向", "下载"))
                        LineMark(
                            x: .value("时间", point.timestamp),
                            y: .value("上传", Double(point.upRate) / 1024.0)
                        )
                        .foregroundStyle(by: .value("方向", "上传"))
                    }
                }
                .chartForegroundStyleScale(["下载": Color("VeluneAccent"), "上传": Color.orange])
                .chartYAxisLabel("KB/s")
                .chartXAxis(.hidden)
                .chartLegend(position: .top, alignment: .trailing)
                .frame(height: 124)
            } else {
                Text(model.tunnel.canDisconnect ? "正在采集实时流量趋势…" : "连接代理后显示实时上下行流量趋势图。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 88, alignment: .center)
            }

            if monitor.readFailed {
                Text("暂时无法读取流量统计，正在重试。").font(.caption).foregroundStyle(.secondary)
            }
            if let runtimeYAMLError {
                Text(runtimeYAMLError)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .background(.background, in: .rect(cornerRadius: 12, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(.primary.opacity(0.08))
                .allowsHitTesting(false)
        }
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

    private func statTile(title: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.caption2).foregroundStyle(.secondary)
            Text(value).font(.callout.weight(.semibold)).monospacedDigit().lineLimit(1).minimumScaleFactor(0.75)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var activeProfileCard: some View {
        desktopCard(title: "当前配置", symbol: "square.stack", actionTitle: "管理配置") {
            model.mainSection = .profiles
        } content: {
            if let selected = model.selected {
                HStack(spacing: 10) {
                    Picker("配置", selection: Binding(get: { model.selectedID }, set: { id in
                        if let id { Task { await model.select(id) } }
                    })) {
                        ForEach(model.profiles) { Text($0.name).tag(Optional($0.id)) }
                    }
                    .labelsHidden()
                    .disabled(model.isBusy || model.preselection.saving)
                    .accessibilityIdentifier("next-connection-profile")

                    if selected.source == .subscription {
                        Button {
                            Task { await model.refreshSubscriptions([selected]) }
                        } label: {
                            if model.refreshingID == selected.id { ProgressView().controlSize(.small) }
                            else { Label("更新", systemImage: "arrow.clockwise") }
                        }
                        .buttonStyle(.bordered)
                        .disabled(model.isBusy)
                    }
                }
                Text((selected.source == .subscription ? "订阅" : "本地") + " · 更新于 " + selected.updatedAt.displayDateTime)
                    .font(.caption).foregroundStyle(.secondary)
                if let usage = selected.usage, let used = usage.used, let total = usage.total, total > 0 {
                    VStack(alignment: .leading, spacing: 4) {
                        ProgressView(value: min(1, Double(used) / Double(total)))
                        HStack {
                            Text("\(Int64(clamping: used).formatted(.byteCount(style: .binary))) / \(Int64(clamping: total).formatted(.byteCount(style: .binary)))")
                            Spacer()
                            if let expires = usage.expiresAt {
                                Text(expires < Date() ? "已到期" : "\(expires.displayDate) 到期")
                                    .foregroundStyle(expires < Date() ? Color.orange : Color.secondary)
                            }
                        }
                        .font(.caption).foregroundStyle(.secondary)
                    }
                }
                if let running = model.running, running.id != selected.id {
                    Text("当前运行中：\(running.name)（重新连接后切换生效）")
                        .font(.caption).foregroundStyle(Color("VeluneAccent"))
                }
            } else {
                Text("未选中任何配置。").font(.callout).foregroundStyle(.secondary)
            }
        }
    }

    private var runtimeSummaryCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center, spacing: 8) {
                Label("运行配置与环境", systemImage: "info.circle")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Button {
                    Task { await openRuntimeYAML() }
                } label: {
                    if loadingRuntimeYAML {
                        ProgressView().controlSize(.small)
                    } else {
                        Label("查看运行配置", systemImage: "doc.text")
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(loadingRuntimeYAML || (model.tunnel.activeIdentity?.profileID ?? model.selectedID) == nil)

                Button {
                    Task { await revealReadOnlyRuntimeConfig() }
                } label: {
                    Label("打开只读目录", systemImage: "folder")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled((model.tunnel.activeIdentity?.profileID ?? model.selectedID) == nil)

                Button("应用设置") {
                    model.mainSection = .settings
                }
                .font(.caption)
                .buttonStyle(.borderless)
            }

            LazyVGrid(columns: [GridItem(.flexible(), spacing: 24), GridItem(.flexible(), spacing: 24)], alignment: .leading, spacing: 8) {
                envRow(label: "应用版本", value: AppVersionInfo.displayVersion)
                envRow(label: "内核版本", value: "Mihomo \(AppVersionInfo.mihomoVersion)")
                envRow(label: "接入方式", value: model.macDriver.accessSummaryForDisplay)
                envRow(
                    label: "混合端口",
                    value: {
                        let portValue = model.tunnel.canDisconnect ? (model.macDriver.activeMixedPort ?? model.macDriver.configuredPort) : model.macDriver.configuredPort
                        let portText = portValue == 0 ? "自动分配" : "\(portValue)"
                        return "\(portText) · \(model.macDriver.allowLAN ? "允许局域网" : "仅本机回环")"
                    }()
                )
                if let report = model.selectedReadiness?.report {
                    envRow(label: "DNS 策略", value: report.dnsStrategy)
                    envRow(label: "Geo / 资源", value: "\(report.resourceCount) 项 · \(Int64(report.resourceTotalBytes).formatted(.byteCount(style: .file)))")
                    if report.totalSkippedCount > 0 {
                        envRow(label: "跳过规则", value: "\(report.totalSkippedCount) 条")
                    }
                }
                envRow(label: "iCloud 同步", value: SyncSettingsCopy.title(model.sync.state.phase))
            }
            .font(.callout)

            if let notice = model.selectedReadiness?.report?.compatibilityNotice {
                Divider()
                Text(notice).font(.caption).foregroundStyle(.secondary).lineLimit(2)
            }
            if let runtimeYAMLError {
                Text(runtimeYAMLError).font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .background(.background, in: .rect(cornerRadius: 12, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(.primary.opacity(0.08))
                .allowsHitTesting(false)
        }
    }

    private func envRow(label: String, value: String) -> some View {
        HStack(spacing: 12) {
            Text(label)
                .foregroundStyle(.secondary)
                .frame(width: 82, alignment: .leading)
            Text(value)
                .monospacedDigit()
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func revealReadOnlyRuntimeConfig() async {
        guard let targetID = model.tunnel.activeIdentity?.profileID ?? model.selectedID else {
            runtimeYAMLError = "请先选择一份配置。"
            return
        }
        runtimeYAMLError = await model.revealReadOnlyRuntimeConfigInFinder(for: targetID)
    }

    private func rateBox(title: String, symbol: String, rate: Int64?) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Label(title, systemImage: symbol).font(.caption).foregroundStyle(.secondary)
            Text(rate.map { $0.formatted(.byteCount(style: .file)) + "/s" } ?? "—")
                .font(.title3.weight(.semibold)).monospacedDigit().minimumScaleFactor(0.75)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func desktopCard<Content: View>(
        title: String,
        symbol: String,
        actionTitle: String,
        action: @escaping () -> Void,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center) {
                Label(title, systemImage: symbol)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Button(actionTitle, action: action)
                    .font(.caption)
                    .buttonStyle(.borderless)
            }
            content()
            Spacer(minLength: 0)
        }
        .padding(16)
        .frame(maxWidth: .infinity, minHeight: 158, maxHeight: .infinity, alignment: .topLeading)
        .background(.background, in: .rect(cornerRadius: 12, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(.primary.opacity(0.08))
                .allowsHitTesting(false)
        }
    }

    private var matchingPrepared: PreparedProfile? {
        guard let profile = model.selected, let result = model.offlineCatalog.prepared,
              result.snapshot.profileID == profile.id, result.sourceRevisionID == profile.revisionID else { return nil }
        return result
    }

    private func primaryLiveGroup(global: Bool) -> ProxyGroupSummary? {
        let visible = model.nodes.groups.filter { !$0.hidden }
        if global { return visible.first { $0.name == "GLOBAL" } }
        let pins = model.nodeCollection.profileID == model.nodeProfileID ? (model.nodeCollection.snapshot?.pins.map(\.name) ?? []) : []
        for pin in pins {
            if let match = visible.first(where: { $0.name == pin && $0.selectable }) { return match }
        }
        let routes = visible.filter { $0.name != "GLOBAL" }
        return routes.first { $0.selectable } ?? routes.first ?? visible.first
    }

    private func primaryCatalogGroup(_ catalog: OfflineNodeCatalog, global: Bool) -> CatalogGroup? {
        let visible = catalog.groups.filter { !$0.hidden }
        if global { return visible.first { $0.name == "GLOBAL" } }
        let routes = visible.filter { $0.name != "GLOBAL" }
        return routes.first { $0.selectable } ?? routes.first ?? visible.first
    }

    private func submitQuickSubscription() {
        let trimmed = quickURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = try? SubscriptionAddress.parse(trimmed) else { return }
        let names = Set(model.profiles.map(\.name))
        var candidate = "我的订阅", number = 1
        while names.contains(candidate) { number += 1; candidate = "我的订阅 \(number)" }
        let name = candidate
        Task {
            let ok = await model.performImport(deferred: false) { library in
                try await library.addSubscription(name: name, url: url, allowUnpreparedResources: false, fallbackToDeferredOnResourceError: true)
            }
            if ok { quickURL = "" }
        }
    }

    private var statusSymbol: String {
        switch model.tunnel.phase {
        case .connected: return "checkmark.circle.fill"
        case .preparing, .starting, .connecting, .verifying, .reasserting, .disconnecting: return "arrow.triangle.2.circlepath.circle.fill"
        case .failed: return "exclamationmark.circle.fill"
        default: return "circle.dashed"
        }
    }

    private var statusColor: Color {
        switch model.tunnel.phase {
        case .connected: return .green
        case .failed: return .orange
        default: return .secondary
        }
    }

    private var statusTitle: String {
        switch model.tunnel.phase {
        case .connected:
            switch (model.macDriver.isTunActive, model.macDriver.isSystemProxyActive) {
            case (true, true): return "TUN + 系统代理已开启"
            case (true, false): return "TUN 已连接"
            case (false, true): return "系统代理已开启"
            case (false, false): return "代理核心运行中（仅本地端口）"
            }
        case .preparing: return "正在读取配置"
        case .starting, .connecting:
            if model.macDriver.tunEnabled { return "正在启动 TUN" }
            return model.macDriver.systemProxyEnabled ? "正在启用系统代理" : "正在启动代理核心"
        case .verifying: return "正在确认会话"
        case .reasserting: return "正在恢复连接"
        case .disconnecting: return "正在停止"
        case .failed: return "连接未完成"
        default: return "未启动"
        }
    }

    private var statusSubtitle: String? {
        if let notice = model.pendingBackgroundUpdateNotice { return notice }
        if model.tunnel.phase == .connected {
            var parts: [String] = []
            if model.macDriver.isTunActive {
                let device = model.macDriver.activeTunDeviceName ?? "utun"
                parts.append("虚拟网卡 \(device)")
            }
            if let port = model.macDriver.activeMixedPort, port > 0 {
                parts.append("混合端口 127.0.0.1:\(port)")
            }
            if !parts.isEmpty {
                return parts.joined(separator: " · ")
            }
        }
        if !model.tunnel.canDisconnect, let readiness = model.selectedReadiness {
            switch readiness.state {
            case .ready: return model.selected.map { "已就绪：\($0.name)" }
            case .readyStale: return "本地版本可用，启动后将在后台检查更新"
            case .missingAttachment: return "缺少本地附件，请先补齐文件"
            case .missing, .versionMismatch, .corrupted: return "需先完成本地校验与准备"
            }
        }
        return nil
    }

    private var primaryButtonTitle: String {
        switch model.tunnel.phase {
        case .preparing, .starting, .connecting, .verifying: return "取消"
        case .disconnecting: return "停止中"
        default: return model.tunnel.canDisconnect ? "停止" : "启动"
        }
    }

    private var primaryButtonSymbol: String {
        switch model.tunnel.phase {
        case .preparing, .starting, .connecting, .verifying: return "xmark"
        case .disconnecting: return "hourglass"
        default: return "power"
        }
    }
}
#endif
