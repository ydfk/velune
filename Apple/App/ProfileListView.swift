import SwiftUI

struct ProfileListView: View {
    @Bindable var model: VeluneAppModel
    @State private var detailProfileID: UUID?

    private var subscriptions: [ProfileRecord] { model.profiles.filter { $0.source == .subscription } }
    private var rows: some View {
        ForEach(model.profiles) { profile in
            let selected = model.selectedID == profile.id
            HStack(alignment: .center, spacing: 10) {
                Button { Task { await model.select(profile.id) } } label: {
                    Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 21))
                        .foregroundStyle(selected ? Color("VeluneAccent") : Color.secondary.opacity(0.6))
                        .frame(width: 26, height: 32)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .disabled(selected)
                .accessibilityLabel((selected ? "已选中 " : "选择 ") + profile.name)
                .accessibilityIdentifier("choose-profile-" + profile.id.uuidString)

                // 显式 Button 搭配 navigationDestination：保证配置摘要满宽可点击，且刷新按钮位于最右侧箭头左侧。
                Button {
                    detailProfileID = profile.id
                } label: {
                    ProfileSummary(
                        profile: profile,
                        running: model.running?.id == profile.id,
                        readiness: selected ? model.selectedReadiness : nil
                    )
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityLabel("打开配置详情 " + profile.name)
                .accessibilityIdentifier("profile-row-" + profile.id.uuidString)

                if profile.source == .subscription {
                    Button { Task { await model.refreshSubscriptions([profile]) } } label: {
                        if model.refreshingID == profile.id {
                            ProgressView().controlSize(.small).frame(width: 28, height: 28)
                        } else {
                            Image(systemName: "arrow.clockwise")
                                .font(.system(size: 15, weight: .medium))
                                .foregroundStyle(Color("VeluneAccent"))
                                .frame(width: 28, height: 28)
                                .contentShape(Rectangle())
                        }
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("更新订阅 " + profile.name)
                    .accessibilityIdentifier("refresh-profile-" + profile.id.uuidString)
                }

                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
            }
            .listRowInsets(EdgeInsets(top: 10, leading: 14, bottom: 10, trailing: 14))
            .contextMenu {
                Button(model.tunnel.canDisconnect ? "下次连接使用" : "设为当前配置") { Task { await model.select(profile.id) } }
                if profile.source == .subscription {
                    Button("更新订阅") { Task { await model.refreshSubscriptions([profile]) } }
                }
                Button("复制为本地配置") { Task { await model.perform { _ = try await $0.duplicateAsLocal(profile.id, name: profile.name + " 副本") } } }
                Button("删除", role: .destructive) { Task { await model.remove([profile.id]) } }
            }
        }
        .onDelete { offsets in
            let ids = offsets.map { model.profiles[$0].id }
            Task { await model.remove(ids) }
        }
        .onMove { offsets, destination in
            var ids = model.profiles.map(\.id)
            ids.move(fromOffsets: offsets, toOffset: destination)
            Task { await model.perform { try await $0.reorder(ids) } }
        }
    }

    var body: some View {
        #if os(macOS)
        MacProfilesView(model: model)
        #else
        List {
            if model.profiles.isEmpty {
                ContentUnavailableView {
                    Label("还没有配置", systemImage: "square.stack")
                } description: { Text("添加订阅、扫码或导入本地文件。") } actions: {
                    Button("添加配置") { model.presentImport() }.buttonStyle(.borderedProminent)
                }.frame(maxWidth: .infinity)
            } else {
                Section {
                    rows
                } header: {
                    Text(model.tunnel.canDisconnect ? "下次连接使用" : "选择配置")
                } footer: {
                    if model.tunnel.canDisconnect { Text("切换或更新配置不会中断当前连接。") }
                }
            }
            if !model.conflictRecoveries.isEmpty {
                Section {
                    NavigationLink { ConflictRecoveryListView(model: model) } label: {
                        Label("冲突恢复", systemImage: "doc.on.doc")
                    }.accessibilityIdentifier("open-conflict-recoveries")
                }
            }
        }
        .disabled(model.isBusy)
        .veluneTopBarTitle("配置")
        .navigationDestination(item: $detailProfileID) { profileID in
            if let profile = model.profiles.first(where: { $0.id == profileID }) {
                ProfileDetailView(model: model, profile: profile)
            }
        }
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                if !model.profiles.isEmpty { EditButton() }
                if subscriptions.count > 1 {
                    Button("更新全部订阅", systemImage: "arrow.triangle.2.circlepath") {
                        Task { await model.refreshSubscriptions(subscriptions) }
                    }.disabled(model.isBusy).accessibilityIdentifier("refresh-subscriptions")
                }
                Button("导入配置", systemImage: "plus") { model.presentImport() }.accessibilityIdentifier("import-profile")
            }
        }
        #endif
    }
}

private struct ProfileSummary: View {
    let profile: ProfileRecord
    let running: Bool
    var readiness: ProfileReadiness?

    private var statusBadge: (text: String, symbol: String, color: Color)? {
        if running {
            return ("正在使用", "water.waves", Color("VeluneAccent"))
        }
        guard let readiness else { return nil }
        switch readiness.state {
        case .ready:
            return ("可连接", "checkmark.circle", Color("VeluneAccent"))
        case .readyStale:
            return ("可连接（后台待更新）", "clock", .secondary)
        case .missingAttachment:
            return ("缺少本地附件", "exclamationmark.triangle", .orange)
        case .missing, .versionMismatch, .corrupted:
            return ("待准备", "arrow.triangle.2.circlepath", .secondary)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(profile.name)
                .font(.body.weight(.semibold))
                .lineLimit(2)
            if let badge = statusBadge {
                // 使用 HStack 替代 Label，避免 SwiftUI List 给 Label 套用超宽图标列导致文字大间距。
                HStack(alignment: .center, spacing: 4) {
                    Image(systemName: badge.symbol)
                        .font(.system(size: 11))
                    Text(badge.text)
                        .font(.caption)
                }
                .foregroundStyle(badge.color)
            }
            Text((profile.source == .subscription ? "订阅" : "本地") + " · " + profile.updatedAt.displayDateTime)
                .font(.caption)
                .foregroundStyle(.secondary)
            if let usage = profile.usage {
                if let used = usage.used, let total = usage.total, total > 0 {
                    ProgressView(value: min(1, Double(used) / Double(total)))
                        .accessibilityLabel("订阅已用流量")
                        .padding(.top, 2)
                    Text("\(Int64(clamping: used).formatted(.byteCount(style: .binary))) / \(Int64(clamping: total).formatted(.byteCount(style: .binary)))")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                if let expires = usage.expiresAt {
                    Text(expires < Date() ? "已于 \(expires.displayDate) 到期" : "\(expires.displayDate) 到期")
                        .font(.caption2)
                        .foregroundStyle(expires < Date() ? Color.orange : Color.secondary)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
