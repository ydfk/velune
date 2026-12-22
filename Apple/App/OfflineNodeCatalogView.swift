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
                    && collection.snapshot?.pins.contains(where: { $0.name == group.name }) != true
                    && (query.isEmpty || group.name.localizedCaseInsensitiveContains(query)
                        || group.members.contains { $0.name.localizedCaseInsensitiveContains(query) })
            }
            // 仅在全局模式将 GLOBAL 置顶；其余模式严格保留配置文件原始顺序。
            let groups = effectiveMode == .global
                ? filtered.sorted { $0.name == "GLOBAL" && $1.name != "GLOBAL" }
                : filtered
            Section("离线策略组") {
                ForEach(groups) { group in
                    let choice = preselection.stale ? nil : preselection.pending?.selections[group.name]?.node
                    Button {
                        let groupQuery = group.name.localizedCaseInsensitiveContains(query) ? "" : query
                        onSelectGroup?(prepared, group, groupQuery)
                    } label: {
                        StrategyRow(
                            name: group.name,
                            manual: group.selectable,
                            detail: choice.map { "下次连接 · " + $0 } ?? group.defaultSelection,
                            count: group.members.count,
                            kind: group.type,
                            showsChevron: true
                        )
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("offline-group-" + group.name)
                }
                if groups.isEmpty { Text("没有其他符合条件的策略组").foregroundStyle(.secondary) }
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
            Text("预选在下次连接时生效，连接后可测速。重新读取可能下载配置资源。")
        }
    }

    private var preselectionStatus: some View {
        Section {
            if preselection.loading { ProgressView("正在读取预选") }
            if preselection.stale {
                Text("已有预选来自其他准备版本，请先清除旧预选，再按当前目录重新选择。").font(.footnote).foregroundStyle(.secondary)
            }
            if let pending = preselection.pending {
                if let mode = pending.mode { LabeledContent("预选模式", value: mode.title) }
                if !pending.selections.isEmpty {
                    Text("已保存 \(pending.selections.count) 个策略组的下次连接预选。").font(.footnote)
                }
                Button("清除全部预选") { Task { await preselection.clear() } }.disabled(!preselection.canClear)
            }
            if !preselection.enabled {
                Text("正在连接或已有运行会话，请先断开再设置离线预选。").font(.footnote).foregroundStyle(.secondary)
            }
            if let failure = preselection.failure { Text(failure).foregroundStyle(.secondary) }
        }
    }
}

/// 对齐 Clash Mi 底部弹窗：离线策略组点击后弹出高密度节点预选列表，选中后自动收起。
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

    private var canEdit: Bool { collection.canEdit && collection.profileID == prepared.snapshot.profileID }

    private var queuedChoice: RoutingNodeChoice? {
        guard preselection.profileID == prepared.snapshot.profileID, !preselection.stale else { return nil }
        return preselection.pending?.selections[group.name]
    }

    private func memberLabel(_ member: CatalogMember, rowNumber: Int, isQueued: Bool) -> some View {
        HStack(alignment: .center, spacing: 8) {
            Text("\(rowNumber)")
                .font(.caption2.monospacedDigit())
                .foregroundStyle(isQueued ? Color("VeluneAccent") : .secondary)
                .frame(minWidth: 22, alignment: .trailing)

            VStack(alignment: .leading, spacing: 1) {
                Text(member.name)
                    .font(.subheadline.weight(isQueued ? .semibold : .regular))
                    .foregroundStyle(isQueued ? Color("VeluneAccent") : .primary)
                    .lineLimit(1)
                Text(member.type)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 4)
            if isQueued {
                Image(systemName: "clock.badge.checkmark")
                    .foregroundStyle(Color("VeluneAccent"))
                    .accessibilityLabel("下次连接预选")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .padding(.vertical, 1)
    }

    private func memberRow(_ member: CatalogMember, rowNumber: Int) -> some View {
        let isQueued = queuedChoice?.node == member.name && queuedChoice?.nodeType == member.type
        return HStack(alignment: .center, spacing: 4) {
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
                .accessibilityLabel("预选 \(member.name)")
                .disabled(!preselection.canQueue || preselection.profileID != prepared.snapshot.profileID)
            } else {
                memberLabel(member, rowNumber: rowNumber, isQueued: isQueued)
            }
            if member.isGroup, let nested = prepared.catalog?.groups.first(where: { $0.name == member.name }) {
                NavigationLink {
                    OfflineCatalogGroupView(prepared: prepared, group: nested, collection: collection, preselection: preselection)
                } label: {
                    Image(systemName: "chevron.right")
                        .font(.caption2.bold())
                        .foregroundStyle(.tertiary)
                        .frame(width: 22, height: 28)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("打开离线策略组 \(member.name)")
            }
            let favorite = NodeFavorite(group: group.name, node: member.name, kind: member.type)
            let saved = collection.snapshot?.contains(favorite) == true
            Button { Task { await collection.apply(.favorite(favorite, enabled: !saved)) } } label: {
                Image(systemName: saved ? "star.fill" : "star")
                    .font(.system(size: 13))
                    .foregroundStyle(saved ? Color.orange : Color.secondary.opacity(0.55))
                    .frame(width: 28, height: 28)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("\(saved ? "取消收藏" : "收藏") \(member.name)")
            .disabled(!canEdit)
        }
        .listRowBackground(isQueued ? Color("VeluneAccent").opacity(0.11) : nil)
        .listRowInsets(EdgeInsets(top: 4, leading: 12, bottom: 4, trailing: 10))
    }

    var body: some View {
        let filtered = Array(group.members.enumerated()).filter { query.isEmpty || $0.element.name.localizedCaseInsensitiveContains(query) }
        List {
            Section {
                HStack(alignment: .center, spacing: 8) {
                    Text(group.selectable ? "预选下次连接" : "自动策略")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                    if let choice = queuedChoice {
                        Text("·")
                            .foregroundStyle(.tertiary)
                        Text(choice.node)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(Color("VeluneAccent"))
                            .lineLimit(1)
                            .accessibilityElement(children: .ignore)
                            .accessibilityLabel("下次连接节点")
                            .accessibilityValue(choice.node)
                            .accessibilityIdentifier("queued-node")
                    } else if !group.defaultSelection.isEmpty {
                        Text("·")
                            .foregroundStyle(.tertiary)
                        Text(group.defaultSelection)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 4)
                    Button(collection.snapshot?.pins.contains(where: { $0.name == group.name }) == true ? "取消固定" : "固定") {
                        Task { await collection.apply(.pin(PinnedNodeGroup(name: group.name, kind: group.type),
                            enabled: collection.snapshot?.pins.contains(where: { $0.name == group.name }) != true)) }
                    }
                    .font(.caption)
                    .buttonStyle(.borderless)
                    .disabled(!canEdit)
                }
                .listRowInsets(EdgeInsets(top: 6, leading: 14, bottom: 6, trailing: 14))
                if !group.selectable { Text("此策略组由内核自动选择，无需手动预选。").font(.footnote).foregroundStyle(.secondary) }
                if preselection.stale {
                    Text("旧预选与当前准备版本不同，尚未应用。").font(.footnote).foregroundStyle(.secondary)
                }
                if preselection.pending != nil {
                    Button("清除全部预选") { Task { await preselection.clear() } }.disabled(!preselection.canClear)
                }
            }
            Section("节点") {
                ForEach(Array(filtered.enumerated()), id: \.element.offset) { position, pair in
                    memberRow(pair.element, rowNumber: position + 1)
                }
            }
            if let failure = collection.failure { Section { Text(failure).foregroundStyle(.secondary) } }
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
                    Button {
                        onCloseSheet()
                    } label: {
                        Image(systemName: "xmark")
                    }
                    .accessibilityLabel("关闭")
                }
            }
        }
    }
}
