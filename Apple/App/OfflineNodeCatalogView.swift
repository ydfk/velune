import SwiftUI

struct OfflineGroupSections: View {
    @Bindable var offline: OfflineCatalogController
    @Bindable var collection: NodeCollectionController
    @Bindable var preselection: PreselectionController
    let query: String
    let filter: StrategyFilter
    var delaySortEnabled: Binding<Bool> = .constant(false)
    var onSelectGroup: ((PreparedProfile, CatalogGroup, String) -> Void)?

    var body: some View {
        if offline.loading { ProgressView("正在读取节点") }
        if offline.preparing { ProgressView("正在准备配置与资源") }
        if let failure = offline.failure { Text(failure).foregroundStyle(.secondary) }
        if let prepared = offline.prepared, let catalog = prepared.catalog {
            let ready = preselection.profileID == prepared.snapshot.profileID && !preselection.stale
            let effectiveMode = (ready ? (preselection.pending?.mode ?? preselection.preferences?.mode) : nil)
                ?? ProxyMode(rawValue: catalog.mode) ?? .rule
            let filtered = catalog.groups.filter { group in
                !group.hidden
                    && (effectiveMode == .global || group.name != "GLOBAL")
                    && (query.isEmpty || group.name.localizedCaseInsensitiveContains(query)
                        || group.members.contains { $0.name.localizedCaseInsensitiveContains(query) })
            }
            // 仅在全局模式将 GLOBAL 置顶；其余模式严格保留配置文件原始顺序。
            let groups = effectiveMode == .global
                ? filtered.sorted { $0.name == "GLOBAL" && $1.name != "GLOBAL" }
                : filtered
            Section("策略组") {
                ForEach(groups) { group in
                    let choice = preselection.stale ? nil : preselection.pending?.selections[group.name]?.node
                    Button {
                        let groupQuery = group.name.localizedCaseInsensitiveContains(query) ? "" : query
                        onSelectGroup?(prepared, group, groupQuery)
                    } label: {
                        StrategyRow(
                            name: group.name,
                            manual: group.selectable,
                            detail: choice ?? group.defaultSelection,
                            count: group.members.count,
                            kind: group.type,
                            iconURL: group.icon,
                            showsChevron: true
                        )
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("offline-group-" + group.name)
                }
                if groups.isEmpty { Text("没有符合条件的策略组").foregroundStyle(.secondary) }
            }
        } else if let prepared = offline.prepared {
            Text(prepared.catalogAvailability == .exceedsLimit ? "节点较多，请连接后分页查看。" : "未生成节点目录，可重新读取或连接后查看。")
        }
        preselectionStatus
        Section {
            Button(offline.prepared == nil ? "读取节点" : "重新读取节点", systemImage: "arrow.clockwise") {
                Task { await offline.refresh() }
            }.disabled(offline.preparing || offline.loading || offline.profileID == nil).accessibilityIdentifier("prepare-offline-catalog")
        } footer: {
            Text("连接前选中的节点将在连接后生效，连接后可测速。")
        }
    }

    private var preselectionStatus: some View {
        Section {
            if preselection.loading { ProgressView("正在读取预选") }
            if preselection.stale {
                Text("已有预选来自旧版本配置，请先清除后再重新选择。").font(.footnote).foregroundStyle(.secondary)
            }
            if let pending = preselection.pending {
                if let mode = pending.mode { LabeledContent("预选模式", value: mode.title) }
                if !pending.selections.isEmpty {
                    Text("已保存 \(pending.selections.count) 个策略组的默认选择。").font(.footnote)
                }
                Button("清除预选") { Task { await preselection.clear() } }.disabled(!preselection.canClear)
            }
            if !preselection.enabled {
                Text("当前已连接，请先断开再修改连接前默认节点。").font(.footnote).foregroundStyle(.secondary)
            }
            if let failure = preselection.failure { Text(failure).foregroundStyle(.secondary) }
        }
    }
}

/// 离线策略组底部弹窗：点击成员直接保存并收起（不再深入子策略组）。
struct OfflineGroupSheetView: View {
    let prepared: PreparedProfile
    let group: CatalogGroup
    @Bindable var collection: NodeCollectionController
    @Bindable var preselection: PreselectionController
    @State var query = ""
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            OfflineCatalogGroupView(
                prepared: prepared,
                group: group,
                collection: collection,
                preselection: preselection,
                query: query,
                isSheet: true,
                onPreselected: { dismiss() },
                onCloseSheet: { dismiss() }
            )
        }
    }
}

struct OfflineCatalogGroupView: View {
    let prepared: PreparedProfile
    let group: CatalogGroup
    @Bindable var collection: NodeCollectionController
    @Bindable var preselection: PreselectionController
    @State var query = ""
    var isSheet = false
    var onPreselected: (() -> Void)?
    var onCloseSheet: (() -> Void)?

    private var queuedChoice: RoutingNodeChoice? {
        guard preselection.profileID == prepared.snapshot.profileID, !preselection.stale else { return nil }
        return preselection.pending?.selections[group.name]
    }

    private func memberLabel(_ member: CatalogMember, rowNumber: Int, isQueued: Bool) -> some View {
        let parts = EmojiNameParts.split(member.name)
        return HStack(alignment: .center, spacing: 8) {
            Text("\(rowNumber)")
                .font(.caption2.monospacedDigit())
                .foregroundStyle(isQueued ? Color("VeluneAccent") : .secondary)
                .frame(minWidth: 22, alignment: .trailing)

            if let emoji = parts.emoji {
                Text(emoji).font(.system(size: 16))
            }

            VStack(alignment: .leading, spacing: 1) {
                Text(parts.title)
                    .font(.subheadline.weight(isQueued ? .semibold : .regular))
                    .foregroundStyle(isQueued ? Color("VeluneAccent") : .primary)
                    .lineLimit(1)
                Text(member.type)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 4)
            if isQueued {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(Color("VeluneAccent"))
                    .accessibilityLabel("已预选")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .padding(.vertical, 2)
    }

    private func memberRow(_ member: CatalogMember, rowNumber: Int) -> some View {
        let isQueued = queuedChoice?.node == member.name && queuedChoice?.nodeType == member.type
        return Group {
            if group.selectable {
                Button {
                    Task {
                        await preselection.queue(group: group.name, node: member.name)
                        if preselection.failure == nil {
                            onPreselected?()
                        }
                    }
                } label: {
                    memberLabel(member, rowNumber: rowNumber, isQueued: isQueued)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("选择 \(member.name)")
                .disabled(!preselection.canQueue || preselection.profileID != prepared.snapshot.profileID)
            } else {
                memberLabel(member, rowNumber: rowNumber, isQueued: isQueued)
            }
        }
        .listRowBackground(isQueued ? Color("VeluneAccent").opacity(0.11) : nil)
        .listRowInsets(EdgeInsets(top: 4, leading: 12, bottom: 4, trailing: 12))
    }

    var body: some View {
        let filtered = Array(group.members.enumerated()).filter { query.isEmpty || $0.element.name.localizedCaseInsensitiveContains(query) }
        List {
            Section {
                HStack(alignment: .center, spacing: 8) {
                    Text(group.selectable ? "连接后默认使用" : "自动策略")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                    if let choice = queuedChoice {
                        Text("·").foregroundStyle(.tertiary)
                        Text(choice.node)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(Color("VeluneAccent"))
                            .lineLimit(1)
                            .accessibilityElement(children: .ignore)
                            .accessibilityLabel("已选节点")
                            .accessibilityValue(choice.node)
                            .accessibilityIdentifier("queued-node")
                    } else if !group.defaultSelection.isEmpty {
                        Text("·").foregroundStyle(.tertiary)
                        Text(group.defaultSelection)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 4)
                }
                .listRowInsets(EdgeInsets(top: 6, leading: 14, bottom: 6, trailing: 14))
                if !group.selectable { Text("此策略组由内核自动选择，无需手动切换。").font(.footnote).foregroundStyle(.secondary) }
                if preselection.stale {
                    Text("旧预选与当前配置版本不同，尚未应用。").font(.footnote).foregroundStyle(.secondary)
                }
                if preselection.pending != nil {
                    Button("清除预选") { Task { await preselection.clear() } }.disabled(!preselection.canClear)
                }
            }
            Section(group.selectable ? "选择节点" : "节点列表") {
                ForEach(Array(filtered.enumerated()), id: \.element.offset) { position, pair in
                    memberRow(pair.element, rowNumber: position + 1)
                }
            }
            if let failure = preselection.failure { Section { Text(failure).foregroundStyle(.secondary) } }
        }
        .navigationTitle(group.name)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .searchable(text: $query, prompt: "搜索节点")
        .toolbar {
            if isSheet, let onCloseSheet {
                ToolbarItem(placement: .cancellationAction) {
                    Button { onCloseSheet() } label: { Image(systemName: "xmark") }
                        .accessibilityLabel("关闭")
                }
            }
        }
    }
}
