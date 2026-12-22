import SwiftUI

struct ProfileDetailView: View {
    @Bindable var model: VeluneAppModel
    let profile: ProfileRecord
    @State private var name = ""
    @State private var renaming = false
    @FocusState private var editingText: Bool
    @State private var editor: ProfileRevisionController?
    @State private var selection: TextSelection?
    @Environment(\.scenePhase) private var scenePhase
    private var current: ProfileRecord { model.profiles.first(where: { $0.id == profile.id }) ?? profile }
    private var sourceKey: String {
        guard let value = model.profiles.first(where: { $0.id == profile.id }) else { return "removed" }
        return value.revisionID.uuidString + value.source.rawValue
    }
    var body: some View {
        ScrollViewReader { scroll in
        Form {
            #if DEBUG && targetEnvironment(simulator)
            if ProfileRevisionUITestSupport.enabled {
                Section {
                    Text("合成配置编辑测试，不建立系统隧道。订阅响应为合成内容，原文与资源由实际服务处理。").foregroundStyle(.secondary)
                    if current.source == .local {
                        Button("测试：另一个本机编辑") {
                            Task { await model.perform { try await ProfileRevisionUITestSupport.changeSource(library: $0, id: profile.id) } }
                        }.accessibilityIdentifier("revision-fixture-source-change").disabled(editor?.busy == true)
                    }
                }
            }
            #endif
            Section {
                if model.selectedID == profile.id {
                    Label(model.tunnel.canDisconnect ? "下次连接使用" : "已选中", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.tint).accessibilityIdentifier("profile-selected")
                } else {
                    Button(model.tunnel.canDisconnect ? "下次连接使用" : "设为当前配置", systemImage: "checkmark.circle") { Task { await model.select(profile.id) } }
                }
                if model.running?.id == current.id { Label("正在使用", systemImage: "water.waves") }
                LabeledContent("上次更新", value: current.updatedAt.displayDateTime)
            }.disabled(model.isBusy || editor?.busy == true)
            if let usage = current.usage {
                Section("订阅信息") {
                    if let used = usage.used { LabeledContent("已用流量", value: ByteCountFormatter.string(fromByteCount: Int64(clamping: used), countStyle: .binary)) }
                    if let total = usage.total { LabeledContent("总额度", value: ByteCountFormatter.string(fromByteCount: Int64(clamping: total), countStyle: .binary)) }
                    if let expiry = usage.expiresAt { LabeledContent("到期时间") { Text(expiry.displayDate) } }
                }
            }
            if current.source == .subscription {
                subscriptionAutoUpdateSection
            }
            if let editor {
                ProfileRevisionSection(editor: editor, current: current, externalBusy: model.isBusy, onChanged: {
                    await model.profileRevisionChanged(profile.id)
                }, selection: $selection, onLocate: { range in
                    scroll.scrollTo("revision-editor", anchor: .top)
                    selection = TextSelection(range: range); editingText = true
                }, editingText: $editingText)
            }
            if let provider = model.resourceProvider {
                Section {
                    NavigationLink {
                        ProfileResourcesView(provider: provider, profile: current) { await model.resourcesUpdated(profile.id) }
                    } label: { Label("配置资源", systemImage: "shippingbox") }
                    .accessibilityIdentifier("profile-resources-link").disabled(editor?.busy == true)
                } footer: {
                    if model.preparationProfileID == current.id, let notice = model.preparationNotice {
                        Text(notice).foregroundStyle(.secondary)
                    }
                }
            }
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
                        }.accessibilityIdentifier("profile-export-link")
                        if current.source == .subscription {
                            NavigationLink("订阅链接与二维码") {
                                SubscriptionLinkView(model: model, profileID: profile.id, provider: library)
                            }.accessibilityIdentifier("subscription-link-navigation")
                        }
                    }
                }
            }.disabled(model.isBusy || editor?.busy == true)
            .alert("重命名", isPresented: $renaming) {
                TextField("名称", text: $name)
                Button("取消", role: .cancel) {}
                Button("保存名称") { Task { await model.perform { try await $0.rename(profile.id, to: name) } } }
                    .disabled(name == current.name || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            if model.selectedID == current.id, let report = model.selectedReadiness?.report {
                Section("兼容与适配摘要") {
                    LabeledContent("目标", value: report.target.title)
                    LabeledContent("DNS 策略", value: report.dnsStrategy)
                    LabeledContent("入站端口", value: report.disabledInbounds ? "已由应用接管" : "无外部入站")
                    LabeledContent("外部控制", value: report.disabledExternalController ? "已关闭" : "未声明")
                    LabeledContent("资源", value: "\(report.resourceCount) 项 · \(Int64(report.resourceTotalBytes).formatted(.byteCount(style: .file)))")
                    if report.totalSkippedCount > 0 {
                        LabeledContent("跳过规则", value: "\(report.totalSkippedCount) 条")
                    }
                    let converted = report.convertedAliases.reduce(0) { $0 + $1.count }
                    if converted > 0 {
                        LabeledContent("转换别名", value: "\(converted) 条 (DEST-PORT → DST-PORT)")
                    }
                    if let notice = report.compatibilityNotice {
                        Text(notice).font(.footnote).foregroundStyle(.secondary)
                    }
                }
            }
        }
        .formStyle(.grouped).navigationTitle(current.name)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        .scrollDismissesKeyboard(.interactively)
        .toolbar {
            ToolbarItemGroup(placement: .keyboard) {
                if editingText {
                    Button("全选") {
                        if let editor { selection = TextSelection(range: editor.draft.startIndex..<editor.draft.endIndex) }
                    }.accessibilityIdentifier("revision-select-all")
                    Spacer()
                    Button("完成编辑") { editingText = false }.accessibilityIdentifier("revision-keyboard-done")
                }
            }
        }
        #endif
        .task(id: sourceKey) {
            guard let current = model.profiles.first(where: { $0.id == profile.id }) else { editor?.invalidateSource(removed: true); return }
            name = current.name
            if let editor { await editor.bind(current) }
            else if let library = model.library {
                let value = ProfileRevisionController(library: library); editor = value; await value.bind(current)
            }
        }
        .onDisappear { editor?.close() }
        .onChange(of: scenePhase) { _, phase in if phase == .background { editor?.cancel() } }
        }
    }

    private var subscriptionAutoUpdateSection: some View {
        let policy = model.subscriptionPolicy(for: current.id)
        return Section {
            Toggle("启用自动更新", isOn: Binding(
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
                        var updated = policy
                        updated.intervalMinutes = value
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
                Toggle(isOn: Binding(
                    get: { policy.preferServerInterval },
                    set: { value in
                        var updated = policy
                        updated.preferServerInterval = value
                        Task { await model.updateSubscriptionPolicy(updated, for: current.id) }
                    }
                )) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("优先使用订阅下发间隔")
                        if let hours = policy.serverIntervalHours {
                            Text("订阅建议每 \(hours) 小时").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                Picker("更新机制", selection: Binding(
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
                if let next = policy.nextUpdateDate(lastUpdatedAt: current.updatedAt) {
                    LabeledContent("下次自动更新", value: next > Date() ? next.displayDateTime : "待下次检查")
                }
            }
        } header: {
            Text("自动更新")
        } footer: {
            Text("默认参考 Clash Mi：每 24 小时检查一次，优先遵循订阅响应头 profile-update-interval；失败后自动冷却 30 分钟且不中断当前连接。")
        }
    }
}
