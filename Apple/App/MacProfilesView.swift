#if os(macOS)
import SwiftUI

/// macOS 桌面端配置视图：顶部快速导入栏 + 自适应配置卡片网格，直达更新、查看、运行配置、编辑与自动更新设置。
struct MacProfilesView: View {
    @Bindable var model: VeluneAppModel
    @State private var quickURL = ""
    @State private var importingQuick = false
    @State private var yamlViewer: YAMLPreviewPayload?
    @State private var editingProfile: ProfileRecord?
    @State private var autoUpdateProfile: ProfileRecord?
    @State private var resourcesProfile: ProfileRecord?
    @State private var previewError: String?

    private var subscriptions: [ProfileRecord] { model.profiles.filter { $0.source == .subscription } }
    private var canSubmitQuickURL: Bool {
        (try? SubscriptionAddress.parse(quickURL.trimmingCharacters(in: .whitespacesAndNewlines))) != nil
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                quickImportBar

                if let previewError {
                    HStack {
                        Image(systemName: "info.circle").foregroundStyle(.orange)
                        Text(previewError).font(.callout).foregroundStyle(.secondary)
                        Spacer()
                        Button("关闭") { self.previewError = nil }.buttonStyle(.borderless)
                    }
                    .padding(10)
                    .background(Color.orange.opacity(0.08), in: .rect(cornerRadius: 8, style: .continuous))
                }

                if !model.conflictRecoveries.isEmpty {
                    NavigationLink { ConflictRecoveryListView(model: model) } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "doc.on.doc").foregroundStyle(.orange)
                            Text("存在 \(model.conflictRecoveries.count) 份冲突恢复副本").font(.callout)
                            Spacer()
                            Image(systemName: "chevron.right").font(.caption.bold()).foregroundStyle(.tertiary)
                        }
                        .padding(12)
                        .background(Color.orange.opacity(0.08), in: .rect(cornerRadius: 10, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("open-conflict-recoveries")
                }

                if model.profiles.isEmpty {
                    ContentUnavailableView {
                        Label("还没有配置", systemImage: "square.stack")
                    } description: {
                        Text("在上方粘贴订阅链接，或点击「本地文件」「节点链接」添加配置。")
                    }
                    .frame(maxWidth: .infinity, minHeight: 280)
                } else {
                    if model.tunnel.canDisconnect {
                        Text("切换或更新配置不会中断当前连接，重新连接后生效。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 320, maximum: 440), spacing: 14)], spacing: 14) {
                        ForEach(model.profiles) { profile in
                            profileCard(profile)
                        }
                    }
                }
            }
            .padding(20)
            .frame(maxWidth: 1320, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .top)
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .navigationTitle("配置")
        .disabled(model.isBusy)
        .sheet(item: $yamlViewer) { payload in
            YAMLViewerSheet(title: payload.title, notice: payload.notice, content: payload.content)
        }
        .sheet(item: $editingProfile) { profile in
            MacProfileEditSheet(model: model, profile: profile)
        }
        .sheet(item: $autoUpdateProfile) { profile in
            MacSubscriptionAutoUpdateSheet(model: model, profile: profile)
        }
        .sheet(item: $resourcesProfile) { profile in
            NavigationStack {
                if let provider = model.resourceProvider {
                    ProfileResourcesView(provider: provider, profile: profile) {
                        await model.resourcesUpdated(profile.id)
                    }
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("完成") { resourcesProfile = nil }
                        }
                    }
                }
            }
            .frame(minWidth: 560, minHeight: 460)
        }
    }

    private var quickImportBar: some View {
        HStack(spacing: 10) {
            TextField("输入订阅链接 (https://...) 快速导入", text: $quickURL)
                .textFieldStyle(.roundedBorder)
                .onSubmit { submitQuickImport() }

            Button {
                submitQuickImport()
            } label: {
                if importingQuick { ProgressView().controlSize(.small) }
                else { Text("导入") }
            }
            .buttonStyle(.borderedProminent)
            .tint(Color("VeluneAccent"))
            .disabled(!canSubmitQuickURL || model.isBusy || importingQuick)
            .accessibilityIdentifier("import-profile")

            Divider().frame(height: 20)

            Button("本地文件", systemImage: "doc") { model.presentImport(.file) }
                .buttonStyle(.bordered)
                .accessibilityIdentifier("start-file-import")

            Button("节点链接", systemImage: "link") { model.presentImport(.nodes) }
                .buttonStyle(.bordered)
                .accessibilityIdentifier("start-node-import")

            if subscriptions.count > 1 {
                Button("更新全部", systemImage: "arrow.triangle.2.circlepath") {
                    Task { await model.refreshSubscriptions(subscriptions) }
                }
                .buttonStyle(.bordered)
                .accessibilityIdentifier("refresh-subscriptions")
            }
        }
        .padding(12)
        .background(.background, in: .rect(cornerRadius: 12, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(.primary.opacity(0.08))
                .allowsHitTesting(false)
        }
    }

    private func profileCard(_ profile: ProfileRecord) -> some View {
        let selected = model.selectedID == profile.id
        let running = model.running?.id == profile.id
        let readiness = selected ? model.selectedReadiness : nil
        let policy = model.subscriptionPolicy(for: profile.id)

        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 8) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(profile.name)
                        .font(.headline)
                        .foregroundStyle(selected || running ? Color("VeluneAccent") : .primary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                    HStack(spacing: 6) {
                        Text(profile.source == .subscription ? "订阅" : "本地")
                        Text("·")
                        Text(profile.updatedAt.displayDateTime)
                        if profile.source == .subscription {
                            Text("·")
                            Text(policy.enabled ? autoUpdateLabel(policy) : "手动更新")
                        }
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                }
                Spacer(minLength: 4)
                statusBadge(running: running, selected: selected, readiness: readiness)
            }

            if let usage = profile.usage {
                VStack(alignment: .leading, spacing: 4) {
                    if let used = usage.used, let total = usage.total, total > 0 {
                        ProgressView(value: min(1, Double(used) / Double(total)))
                        HStack {
                            Text("\(Int64(clamping: used).formatted(.byteCount(style: .binary))) / \(Int64(clamping: total).formatted(.byteCount(style: .binary)))")
                            Spacer()
                            if let expires = usage.expiresAt {
                                Text(expires < Date() ? "已到期" : "\(expires.displayDate) 到期")
                                    .foregroundStyle(expires < Date() ? Color.orange : Color.secondary)
                            }
                        }
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    } else if let expires = usage.expiresAt {
                        Text(expires < Date() ? "已于 \(expires.displayDate) 到期" : "\(expires.displayDate) 到期")
                            .font(.caption2)
                            .foregroundStyle(expires < Date() ? Color.orange : Color.secondary)
                    }
                }
            } else {
                Spacer(minLength: 4)
            }

            Divider()

            HStack(spacing: 6) {
                if !selected {
                    Button("设为当前") {
                        Task { await model.select(profile.id) }
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(Color("VeluneAccent"))
                    .controlSize(.small)
                    .accessibilityIdentifier("choose-profile-" + profile.id.uuidString)
                } else {
                    Label(running ? "正在使用" : "已选中", systemImage: "checkmark.circle.fill")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(running ? .green : Color("VeluneAccent"))
                }

                Spacer(minLength: 4)

                if profile.source == .subscription {
                    Button {
                        Task { await model.refreshSubscriptions([profile]) }
                    } label: {
                        if model.refreshingID == profile.id { ProgressView().controlSize(.small) }
                        else { Label("更新", systemImage: "arrow.clockwise") }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .accessibilityIdentifier("refresh-profile-" + profile.id.uuidString)
                }

                Button("查看") {
                    Task { await openSourceYAML(profile) }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Button("编辑") {
                    editingProfile = profile
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Menu {
                    Button("查看运行配置", systemImage: "cpu") {
                        Task { await openRuntimeYAML(profile) }
                    }
                    if profile.source == .subscription {
                        Button("自动更新设置…", systemImage: "clock.arrow.circlepath") {
                            autoUpdateProfile = profile
                        }
                    }
                    Button("配置资源", systemImage: "shippingbox") {
                        resourcesProfile = profile
                    }
                    Button("复制为本地配置", systemImage: "doc.on.doc") {
                        Task { await model.perform { _ = try await $0.duplicateAsLocal(profile.id, name: profile.name + " 副本") } }
                    }
                    Divider()
                    Button("删除", systemImage: "trash", role: .destructive) {
                        Task { await model.remove([profile.id]) }
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .accessibilityIdentifier("profile-row-" + profile.id.uuidString)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, minHeight: 152, alignment: .topLeading)
        .background(selected ? Color("VeluneAccent").opacity(0.06) : Color(nsColor: .controlBackgroundColor),
                    in: .rect(cornerRadius: 12, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(selected ? Color("VeluneAccent") : .primary.opacity(0.08), lineWidth: selected ? 1.5 : 1)
                .allowsHitTesting(false)
        }
        .contextMenu {
            if !selected {
                Button("设为当前配置") { Task { await model.select(profile.id) } }
            }
            if profile.source == .subscription {
                Button("立即更新", systemImage: "arrow.clockwise") { Task { await model.refreshSubscriptions([profile]) } }
                Button("自动更新设置…", systemImage: "clock.arrow.circlepath") { autoUpdateProfile = profile }
            }
            Button("查看配置 YAML", systemImage: "doc.text") { Task { await openSourceYAML(profile) } }
            Button("查看运行配置", systemImage: "cpu") { Task { await openRuntimeYAML(profile) } }
            Button("编辑配置", systemImage: "pencil") { editingProfile = profile }
            Button("配置资源", systemImage: "shippingbox") { resourcesProfile = profile }
            Divider()
            Button("删除", systemImage: "trash", role: .destructive) { Task { await model.remove([profile.id]) } }
        }
    }

    private func autoUpdateLabel(_ policy: SubscriptionUpdatePolicy) -> String {
        if policy.preferServerInterval, let serverHours = policy.serverIntervalHours, serverHours >= 1 {
            return "每 \(min(serverHours, 8760)) 小时"
        }
        if let preset = SubscriptionUpdatePolicy.presetIntervals.first(where: { $0.minutes == policy.intervalMinutes }) {
            return preset.title
        }
        return "每 \(policy.intervalMinutes) 分钟"
    }

    @ViewBuilder
    private func statusBadge(running: Bool, selected: Bool, readiness: ProfileReadiness?) -> some View {
        if running {
            badge("正在使用", color: .green)
        } else if let readiness {
            switch readiness.state {
            case .ready: badge("可连接", color: Color("VeluneAccent"))
            case .readyStale: badge("待检查", color: .secondary)
            case .missingAttachment: badge("缺附件", color: .orange)
            case .missing, .versionMismatch, .corrupted: badge("待准备", color: .secondary)
            }
        } else if selected {
            badge("已选中", color: Color("VeluneAccent"))
        }
    }

    private func badge(_ title: String, color: Color) -> some View {
        Text(title)
            .font(.caption2.weight(.medium))
            .foregroundStyle(color)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(color.opacity(0.12), in: Capsule())
    }

    private func openSourceYAML(_ profile: ProfileRecord) async {
        previewError = nil
        do {
            let text = try await model.loadProfileSourceYAML(profile.id)
            yamlViewer = YAMLPreviewPayload(
                title: profile.name + (profile.source == .subscription ? " · 订阅原文" : " · 配置原文"),
                notice: "只读预览原始 YAML 内容，支持复制，不可修改。",
                content: text
            )
        } catch {
            previewError = AppErrorText.message(error)
        }
    }

    private func openRuntimeYAML(_ profile: ProfileRecord) async {
        previewError = nil
        switch await model.loadRuntimeYAML(for: profile.id) {
        case .loaded(let text, let title, let notice):
            yamlViewer = YAMLPreviewPayload(title: "\(profile.name) · \(title)", notice: notice, content: text)
        case .unavailable(let message):
            previewError = message
        }
    }

    private func submitQuickImport() {
        let trimmed = quickURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = try? SubscriptionAddress.parse(trimmed) else { return }
        let names = Set(model.profiles.map(\.name))
        var candidate = "我的订阅", number = 1
        while names.contains(candidate) { number += 1; candidate = "我的订阅 \(number)" }
        let name = candidate
        importingQuick = true
        model.pendingQuickDeferredURL = nil
        model.pendingQuickDeferredName = nil
        Task {
            defer { importingQuick = false }
            let ok = await model.performImport(deferred: false) { library in
                try await library.addSubscription(name: name, url: url, allowUnpreparedResources: false, fallbackToDeferredOnResourceError: true)
            }
            if ok {
                quickURL = ""
            } else if model.importResourceDownloadFailed {
                model.pendingQuickDeferredURL = url
                model.pendingQuickDeferredName = name
            }
        }
    }
}

private struct MacProfileEditSheet: View {
    @Bindable var model: VeluneAppModel
    let profile: ProfileRecord
    @Environment(\.dismiss) private var dismiss

    @State private var name = ""
    @State private var subscriptionURLText = ""
    @State private var localYAML = ""
    @State private var loadingYAML = false
    @State private var saving = false
    @State private var localError: String?

    var body: some View {
        NavigationStack {
            Form {
                Section("基本信息") {
                    TextField("配置名称", text: $name)
                    if profile.source == .subscription {
                        TextField("新订阅链接（留空保持不变）", text: $subscriptionURLText)
                            .font(.callout.monospaced())
                    }
                }
                if profile.source == .subscription {
                    Section("自动更新") {
                        let policy = model.subscriptionPolicy(for: profile.id)
                        Toggle("启用自动更新", isOn: Binding(
                            get: { policy.enabled },
                            set: { value in
                                var next = policy
                                next.enabled = value
                                Task { await model.updateSubscriptionPolicy(next, for: profile.id) }
                            }
                        ))
                        if policy.enabled {
                            Picker("更新周期", selection: Binding(
                                get: { policy.intervalMinutes },
                                set: { value in
                                    let next = policy.applyingManualInterval(value)
                                    Task { await model.updateSubscriptionPolicy(next, for: profile.id) }
                                }
                            )) {
                                ForEach(SubscriptionUpdatePolicy.presetIntervals, id: \.minutes) { item in
                                    Text(item.title).tag(item.minutes)
                                }
                            }
                        }
                    }
                } else {
                    Section("YAML 内容") {
                        if loadingYAML {
                            ProgressView("正在读取原文…")
                        } else {
                            TextEditor(text: $localYAML)
                                .font(.system(.footnote, design: .monospaced))
                                .frame(minHeight: 280)
                        }
                    }
                }
                if let localError {
                    Section { Text(localError).foregroundStyle(.red).font(.caption) }
                }
            }
            .formStyle(.grouped)
            .navigationTitle("编辑配置")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        Task { await save() }
                    }
                    .disabled(saving || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        .frame(minWidth: 560, minHeight: profile.source == .local ? 520 : 320)
        .task {
            name = profile.name
            if profile.source == .local {
                loadingYAML = true
                defer { loadingYAML = false }
                localYAML = (try? await model.loadProfileSourceYAML(profile.id)) ?? ""
            }
        }
    }

    private func save() async {
        saving = true
        localError = nil
        defer { saving = false }
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedName != profile.name {
            let renamed = await model.perform { try await $0.rename(profile.id, to: trimmedName) }
            if !renamed {
                localError = model.errorMessage ?? "保存名称失败。"
                return
            }
        }
        if profile.source == .subscription {
            let trimmedURL = subscriptionURLText.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedURL.isEmpty {
                let updated = await model.updateSubscriptionURL(profile.id, urlString: trimmedURL)
                if !updated {
                    localError = model.errorMessage ?? "订阅链接无效。"
                    return
                }
            }
        } else {
            let bytes = Data(localYAML.utf8)
            let ok = await model.perform { library in
                _ = try await library.editLocal(profile.id, content: bytes, expectedRevisionID: nil, allowUnpreparedResources: false)
            }
            if !ok {
                localError = model.errorMessage ?? "YAML 未通过校验。"
                return
            }
        }
        dismiss()
    }
}

private struct MacSubscriptionAutoUpdateSheet: View {
    @Bindable var model: VeluneAppModel
    let profile: ProfileRecord
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let policy = model.subscriptionPolicy(for: profile.id)
        NavigationStack {
            Form {
                Section("自动更新") {
                    Toggle("启用自动更新", isOn: Binding(
                        get: { policy.enabled },
                        set: { value in
                            var next = policy
                            next.enabled = value
                            Task { await model.updateSubscriptionPolicy(next, for: profile.id) }
                        }
                    ))
                    if policy.enabled {
                        Picker("更新周期", selection: Binding(
                            get: { policy.intervalMinutes },
                            set: { value in
                                let next = policy.applyingManualInterval(value)
                                Task { await model.updateSubscriptionPolicy(next, for: profile.id) }
                            }
                        )) {
                            ForEach(SubscriptionUpdatePolicy.presetIntervals, id: \.minutes) { item in
                                Text(item.title).tag(item.minutes)
                            }
                        }
                        Picker("触发时机", selection: Binding(
                            get: { policy.trigger },
                            set: { value in
                                var next = policy
                                next.trigger = value
                                Task { await model.updateSubscriptionPolicy(next, for: profile.id) }
                            }
                        )) {
                            ForEach(SubscriptionUpdateTrigger.allCases, id: \.self) { trigger in
                                Text(trigger.title).tag(trigger)
                            }
                        }
                        Toggle("遵循订阅返回周期", isOn: Binding(
                            get: { policy.preferServerInterval },
                            set: { value in
                                var next = policy
                                next.preferServerInterval = value
                                Task { await model.updateSubscriptionPolicy(next, for: profile.id) }
                            }
                        ))
                        if policy.preferServerInterval, policy.serverIntervalHours != nil {
                            LabeledContent("实际生效周期", value: policy.effectiveIntervalDescription)
                        }
                        if let nextDate = policy.nextUpdateDate(lastUpdatedAt: profile.updatedAt) {
                            LabeledContent("预计下次更新", value: nextDate > Date() ? nextDate.displayDateTime : "待下次检查")
                        }
                        if let checkedAt = policy.lastCheckedAt {
                            LabeledContent("上次自动检查", value: "\(checkedAt.displayDateTime)\(policy.lastOutcomeTitle.map { " · \($0)" } ?? "")")
                        }
                    }
                }
            }
            .formStyle(.grouped)
            .navigationTitle("自动更新 · \(profile.name)")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
        .frame(minWidth: 440, minHeight: 300)
    }
}
#endif
