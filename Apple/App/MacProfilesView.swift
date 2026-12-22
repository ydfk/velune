#if os(macOS)
import SwiftUI

/// macOS 桌面端配置视图：参考 Clash Verge Rev，顶部直填订阅 URL 快速导入，下方自适应多列配置卡片网格。
struct MacProfilesView: View {
    @Bindable var model: VeluneAppModel
    @State private var quickURL = ""
    @State private var importingQuick = false

    private var subscriptions: [ProfileRecord] { model.profiles.filter { $0.source == .subscription } }
    private var canSubmitQuickURL: Bool {
        (try? SubscriptionAddress.parse(quickURL.trimmingCharacters(in: .whitespacesAndNewlines))) != nil
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                quickImportBar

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
                        Text("切换或更新配置不会中断当前连接，下次连接时生效。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 270, maximum: 380), spacing: 14)], spacing: 14) {
                        ForEach(model.profiles) { profile in
                            profileCard(profile)
                        }
                    }
                }
            }
            .padding(20)
            .frame(maxWidth: 1280, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .top)
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .navigationTitle("配置")
        .disabled(model.isBusy)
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

        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 8) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(profile.name)
                        .font(.headline)
                        .foregroundStyle(selected ? Color("VeluneAccent") : .primary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                    Text((profile.source == .subscription ? "订阅" : "本地") + " · " + profile.updatedAt.displayDateTime)
                        .font(.caption)
                        .foregroundStyle(.secondary)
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

            HStack(spacing: 8) {
                if !selected {
                    Button(model.tunnel.canDisconnect ? "下次使用" : "设为当前") {
                        Task { await model.select(profile.id) }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .accessibilityIdentifier("choose-profile-" + profile.id.uuidString)
                } else {
                    Label(model.tunnel.canDisconnect ? "下次连接" : "已选中", systemImage: "checkmark.circle.fill")
                        .font(.caption)
                        .foregroundStyle(Color("VeluneAccent"))
                }

                Spacer()

                if profile.source == .subscription {
                    Button {
                        Task { await model.refreshSubscriptions([profile]) }
                    } label: {
                        if model.refreshingID == profile.id { ProgressView().controlSize(.small) }
                        else { Image(systemName: "arrow.clockwise") }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .help("更新订阅")
                    .accessibilityIdentifier("refresh-profile-" + profile.id.uuidString)
                }

                NavigationLink {
                    ProfileDetailView(model: model, profile: profile)
                } label: {
                    Text("详情")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .accessibilityIdentifier("profile-row-" + profile.id.uuidString)

                Menu {
                    Button("复制为本地配置", systemImage: "doc.on.doc") {
                        Task { await model.perform { _ = try await $0.duplicateAsLocal(profile.id, name: profile.name + " 副本") } }
                    }
                    Divider()
                    Button("删除", systemImage: "trash", role: .destructive) {
                        Task { await model.remove([profile.id]) }
                    }
                } label: {
                    Image(systemName: "ellipsis")
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, minHeight: 146, alignment: .topLeading)
        .background(selected ? Color("VeluneAccent").opacity(0.06) : Color(nsColor: .controlBackgroundColor),
                    in: .rect(cornerRadius: 12, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(selected ? Color("VeluneAccent") : .primary.opacity(0.08), lineWidth: selected ? 1.5 : 1)
                .allowsHitTesting(false)
        }
        .contentShape(Rectangle())
        .onTapGesture {
            if !selected { Task { await model.select(profile.id) } }
        }
    }

    @ViewBuilder
    private func statusBadge(running: Bool, selected: Bool, readiness: ProfileReadiness?) -> some View {
        if running {
            badge("运行中", color: .green)
        } else if let readiness {
            switch readiness.state {
            case .ready: badge("可连接", color: Color("VeluneAccent"))
            case .readyStale: badge("后台待更新", color: .secondary)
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
#endif
