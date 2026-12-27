import SwiftUI

struct ProfileDetailView: View {
    @Bindable var model: VeluneAppModel
    let profile: ProfileRecord
    @State private var name = ""
    @State private var renaming = false
    @State private var sourceViewer: YAMLPreviewPayload?
    @State private var runtimeViewer: YAMLPreviewPayload?
    @State private var viewerError: String?
    @State private var loadingSource = false
    @State private var loadingRuntime = false
    @State private var showingEditorSheet = false
    @FocusState private var editingText: Bool
    @State private var editor: ProfileRevisionController?
    @State private var selection: TextSelection?
    @Environment(\.scenePhase) private var scenePhase

    private var current: ProfileRecord { model.profiles.first(where: { $0.id == profile.id }) ?? profile }
    private var isSelected: Bool { model.selectedID == current.id }
    private var isRunning: Bool { model.running?.id == current.id }
    private var sourceKey: String {
        guard let value = model.profiles.first(where: { $0.id == profile.id }) else { return "removed" }
        return value.revisionID.uuidString + value.source.rawValue
    }

    var body: some View {
        Form {
            #if DEBUG && targetEnvironment(simulator)
            if ProfileRevisionUITestSupport.enabled {
                Section {
                    Text("合成配置编辑测试，不建立系统隧道。").foregroundStyle(.secondary)
                    if current.source == .local {
                        Button("测试：另一个本机编辑") {
                            Task { await model.perform { try await ProfileRevisionUITestSupport.changeSource(library: $0, id: profile.id) } }
                        }
                        .accessibilityIdentifier("revision-fixture-source-change")
                        .disabled(editor?.busy == true)
                    }
                }
            }
            #endif

            // 1. 当前使用状态 + 手动更新
            Section {
                if isRunning {
                    Label("正在使用", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                        .accessibilityIdentifier("profile-selected")
                } else if isSelected {
                    Label("当前选中", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(Color("VeluneAccent"))
                        .accessibilityIdentifier("profile-selected")
                } else {
                    Button("设为当前配置", systemImage: "checkmark.circle") {
                        Task { await model.select(profile.id) }
                    }
                }
                LabeledContent("来源", value: current.source == .subscription ? "订阅" : "本地文件")
                LabeledContent("上次更新", value: current.updatedAt.displayDateTime)
                if current.source == .subscription {
                    Button {
                        Task { await model.refreshSubscriptions([current]) }
                    } label: {
                        HStack {
                            Label("立即更新", systemImage: "arrow.clockwise")
                            Spacer()
                            if model.refreshingID == current.id {
                                ProgressView().controlSize(.small)
                            }
                        }
                    }
                    .disabled(model.isBusy)
                }
            } footer: {
                if model.tunnel.canDisconnect && (isSelected || isRunning) {
                    Text("更新或切换配置不会中断当前连接，重新连接后生效。")
                }
            }
            .disabled(model.isBusy || editor?.busy == true)

            // 2. 自动更新（仅订阅，精简）
            if current.source == .subscription {
                subscriptionAutoUpdateSection
            }

            // 3. 查看配置 / 当前运行配置
            Section("配置内容") {
                Button {
                    Task { await openSourceYAML() }
                } label: {
                    HStack {
                        Label("查看配置 YAML", systemImage: "doc.text")
                        Spacer()
                        if loadingSource { ProgressView().controlSize(.small) }
                    }
                }
                .disabled(loadingSource)
                .accessibilityIdentifier("revision-open")

                Button {
                    Task { await openRuntimeYAML() }
                } label: {
                    HStack {
                        Label("查看当前运行配置", systemImage: "cpu")
                        Spacer()
                        if loadingRuntime { ProgressView().controlSize(.small) }
                    }
                }
                .disabled(loadingRuntime)

                if current.source == .local {
                    Button("编辑 YAML", systemImage: "pencil.line") {
                        showingEditorSheet = true
                    }
                    .disabled(model.isBusy || editor?.busy == true)
                }

                if let viewerError {
                    Text(viewerError).font(.footnote).foregroundStyle(.secondary)
                }
            }

            // 4. 配置资源
            if let provider = model.resourceProvider {
                Section {
                    NavigationLink {
                        ProfileResourcesView(provider: provider, profile: current) {
                            await model.resourcesUpdated(profile.id)
                        }
                    } label: {
                        Label("配置资源", systemImage: "shippingbox")
                    }
                    .accessibilityIdentifier("profile-resources-link")
                    .disabled(editor?.busy == true)
                }
            }

            // 5. 订阅用量
            if let usage = current.usage {
                Section("订阅信息") {
                    if let used = usage.used {
                        LabeledContent("已用流量", value: ByteCountFormatter.string(fromByteCount: Int64(clamping: used), countStyle: .binary))
                    }
                    if let total = usage.total {
                        LabeledContent("总额度", value: ByteCountFormatter.string(fromByteCount: Int64(clamping: total), countStyle: .binary))
                    }
                    if let expiry = usage.expiresAt {
                        LabeledContent("到期时间") { Text(expiry.displayDate) }
                    }
                }
            }

            // 6. 管理与分享
            Section {
                DisclosureGroup("管理与分享") {
                    Button("重命名", systemImage: "pencil") { name = current.name; renaming = true }
                    if current.source == .subscription {
                        Button("复制为本地配置", systemImage: "doc.on.doc") {
                            Task { await model.perform { _ = try await $0.duplicateAsLocal(profile.id, name: current.name + " 副本") } }
                        }
                    }
                    if let library = model.library {
                        NavigationLink("导出与分享") {
                            ProfileExportView(model: model, profileID: profile.id, provider: library)
                        }
                        .accessibilityIdentifier("profile-export-link")
                        if current.source == .subscription {
                            NavigationLink("订阅链接与二维码") {
                                SubscriptionLinkView(model: model, profileID: profile.id, provider: library)
                            }
                            .accessibilityIdentifier("subscription-link-navigation")
                        }
                    }
                }
            }
            .disabled(model.isBusy || editor?.busy == true)
        }
        .formStyle(.grouped)
        .navigationTitle(current.name)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .alert("重命名", isPresented: $renaming) {
            TextField("名称", text: $name)
            Button("取消", role: .cancel) {}
            Button("保存名称") { Task { await model.perform { try await $0.rename(profile.id, to: name) } } }
                .disabled(name == current.name || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .sheet(item: $sourceViewer) { payload in
            YAMLViewerSheet(title: payload.title, notice: payload.notice, content: payload.content)
        }
        .sheet(item: $runtimeViewer) { payload in
            YAMLViewerSheet(title: payload.title, notice: payload.notice, content: payload.content)
        }
        .sheet(isPresented: $showingEditorSheet) {
            NavigationStack {
                Form {
                    if let editor {
                        ProfileRevisionSection(
                            editor: editor,
                            current: current,
                            externalBusy: model.isBusy,
                            onChanged: { await model.profileRevisionChanged(profile.id) },
                            selection: $selection,
                            onLocate: { range in
                                selection = TextSelection(range: range)
                                editingText = true
                            },
                            editingText: $editingText
                        )
                    }
                }
                .formStyle(.grouped)
                .navigationTitle("编辑 YAML")
                #if os(iOS)
                .navigationBarTitleDisplayMode(.inline)
                #endif
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("完成") { showingEditorSheet = false }
                    }
                }
            }
            #if os(macOS)
            .frame(minWidth: 680, minHeight: 500)
            #endif
        }
        .task(id: sourceKey) {
            guard let current = model.profiles.first(where: { $0.id == profile.id }) else {
                editor?.invalidateSource(removed: true)
                return
            }
            name = current.name
            if let editor { await editor.bind(current) }
            else if let library = model.library {
                let value = ProfileRevisionController(library: library)
                editor = value
                await value.bind(current)
            }
        }
        .onDisappear { editor?.close() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background { editor?.cancel() }
        }
    }

    private var subscriptionAutoUpdateSection: some View {
        let policy = model.subscriptionPolicy(for: current.id)
        return Section("自动更新") {
            Toggle("自动更新", isOn: Binding(
                get: { policy.enabled },
                set: { value in
                    var updated = policy
                    updated.enabled = value
                    Task { await model.updateSubscriptionPolicy(updated, for: current.id) }
                }
            ))
            if policy.enabled {
                Picker("更新周期", selection: Binding(
                    get: { policy.intervalMinutes },
                    set: { value in
                        let updated = policy.applyingManualInterval(value)
                        Task { await model.updateSubscriptionPolicy(updated, for: current.id) }
                    }
                )) {
                    ForEach(SubscriptionUpdatePolicy.presetIntervals, id: \.minutes) { item in
                        Text(item.title).tag(item.minutes)
                    }
                    if !SubscriptionUpdatePolicy.presetIntervals.contains(where: { $0.minutes == policy.intervalMinutes }) {
                        Text("每 \(policy.intervalMinutes) 分钟").tag(policy.intervalMinutes)
                    }
                }
                Picker("触发时机", selection: Binding(
                    get: { policy.trigger },
                    set: { value in
                        var updated = policy
                        updated.trigger = value
                        Task { await model.updateSubscriptionPolicy(updated, for: current.id) }
                    }
                )) {
                    ForEach(SubscriptionUpdateTrigger.allCases, id: \.self) { trigger in
                        Text(trigger.title).tag(trigger)
                    }
                }
                Toggle("遵循订阅返回周期", isOn: Binding(
                    get: { policy.preferServerInterval },
                    set: { value in
                        var updated = policy
                        updated.preferServerInterval = value
                        Task { await model.updateSubscriptionPolicy(updated, for: current.id) }
                    }
                ))
                if policy.preferServerInterval, policy.serverIntervalHours != nil {
                    LabeledContent("实际生效周期", value: policy.effectiveIntervalDescription)
                }
                if let nextDate = policy.nextUpdateDate(lastUpdatedAt: current.updatedAt) {
                    LabeledContent("预计下次更新", value: nextDate > Date() ? nextDate.displayDateTime : "待下次检查")
                }
                if let checkedAt = policy.lastCheckedAt {
                    LabeledContent("上次自动检查", value: "\(checkedAt.displayDateTime)\(policy.lastOutcomeTitle.map { " · \($0)" } ?? "")")
                }
            }
        }
    }

    private func openSourceYAML() async {
        loadingSource = true
        viewerError = nil
        defer { loadingSource = false }
        do {
            let text = try await model.loadProfileSourceYAML(current.id)
            sourceViewer = YAMLPreviewPayload(
                title: current.source == .subscription ? "订阅原文 YAML" : "配置原文 YAML",
                notice: current.source == .subscription ? "只读预览订阅下载的原始 YAML，支持复制。" : "只读预览本机配置原文，如需修改请点击「编辑 YAML」。",
                content: text
            )
        } catch {
            viewerError = AppErrorText.message(error)
        }
    }

    private func openRuntimeYAML() async {
        loadingRuntime = true
        viewerError = nil
        defer { loadingRuntime = false }
        switch await model.loadRuntimeYAML(for: current.id) {
        case .loaded(let text, let title, let notice):
            runtimeViewer = YAMLPreviewPayload(title: title, notice: notice, content: text)
        case .unavailable(let message):
            viewerError = message
        }
    }
}

struct YAMLPreviewPayload: Identifiable {
    let id = UUID()
    let title: String
    let notice: String?
    let content: String
}
