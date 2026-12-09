import SwiftUI

struct OfflineNodeCatalogView: View {
    @Bindable var offline: OfflineCatalogController
    @Bindable var collection: NodeCollectionController
    @Bindable var preselection: PreselectionController
    @State private var query = ""

    var body: some View {
        List {
            Section {
                Text("这是准备时的配置目录。预选在下次连接启动时核对并应用，测速需连接后操作。")
                    .font(.footnote).foregroundStyle(.secondary)
                if let prepared = offline.prepared {
                    LabeledContent("准备时间") { Text(prepared.preparedAt, format: .dateTime.year().month().day().hour().minute()) }
                }
                Button(offline.prepared == nil ? "准备节点目录" : "重新准备") { Task { await offline.refresh() } }
                    .disabled(offline.preparing || offline.loading || offline.profileID == nil).accessibilityIdentifier("prepare-offline-catalog")
            }
            preselectionStatus
            if offline.loading { ProgressView("正在读取准备记录") }
            if offline.preparing { ProgressView("正在准备配置与资源") }
            if let failure = offline.failure { Section { Text(failure).foregroundStyle(.secondary) } }
            if let prepared = offline.prepared {
                if let catalog = prepared.catalog {
                    Section("策略组") {
                        ForEach(catalog.groups.filter { group in
                            (!group.hidden || collection.snapshot?.pins.contains(where: { $0.name == group.name }) == true)
                                && (query.isEmpty || group.name.localizedCaseInsensitiveContains(query))
                        }) { group in
                            NavigationLink {
                                OfflineCatalogGroupView(prepared: prepared, group: group, collection: collection, preselection: preselection)
                            } label: {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(group.name).font(.headline)
                                    Text("\(group.type) · \(group.members.count) 个成员").font(.subheadline).foregroundStyle(.secondary)
                                }.padding(.vertical, 4)
                            }.accessibilityIdentifier("offline-group-" + group.name)
                        }
                    }
                } else {
                    Text(prepared.catalogAvailability == .exceedsLimit
                         ? "节点目录超过离线显示范围，仍可连接后分页查看节点。"
                         : "这份准备结果未能生成目录，仍可尝试连接或重新准备。")
                        .foregroundStyle(.secondary)
                }
            }
        }.navigationTitle("离线节点目录")
            .searchable(text: $query, prompt: "搜索策略组")
            .task(id: offline.prepared?.snapshot.revisionID) {
                guard let prepared = offline.prepared else {
                    await preselection.bind(profileID: offline.profileID, preparation: nil)
                    return
                }
                let identity = await Task.detached {
                    RoutingPreparationIdentity(sourceRevisionID: prepared.sourceRevisionID, yaml: prepared.snapshot.yaml)
                }.value
                guard !Task.isCancelled, offline.prepared?.snapshot.revisionID == prepared.snapshot.revisionID else { return }
                await preselection.bind(profileID: prepared.snapshot.profileID, preparation: identity)
            }
    }

    private var preselectionStatus: some View {
        Section {
            if preselection.loading { ProgressView("正在读取预选") }
            if preselection.stale {
                Text("已有预选来自其他准备版本，请先清除旧预选，再按当前目录重新选择。").font(.footnote).foregroundStyle(.secondary)
            }
            if let pending = preselection.pending {
                Text("已保存 \(pending.selections.count) 个策略组的下次连接预选。").font(.footnote)
                Button("清除全部预选") { Task { await preselection.clear() } }.disabled(!preselection.canClear)
            }
            if !preselection.enabled {
                Text("正在连接或已有运行会话，请先断开再设置离线预选。").font(.footnote).foregroundStyle(.secondary)
            }
            if let failure = preselection.failure { Text(failure).foregroundStyle(.secondary) }
        }
    }
}

struct OfflineCatalogGroupView: View {
    let prepared: PreparedProfile
    let group: CatalogGroup
    @Bindable var collection: NodeCollectionController
    @Bindable var preselection: PreselectionController
    @State private var query = ""

    private var canEdit: Bool { collection.canEdit && collection.profileID == prepared.snapshot.profileID }

    private var queuedChoice: RoutingNodeChoice? {
        guard preselection.profileID == prepared.snapshot.profileID, !preselection.stale else { return nil }
        return preselection.pending?.selections[group.name]
    }

    private func memberLabel(_ member: CatalogMember) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 4) {
                Text(member.name).font(.headline)
                Text(member.type).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if queuedChoice?.node == member.name && queuedChoice?.nodeType == member.type {
                Image(systemName: "clock.badge.checkmark").foregroundStyle(.tint).accessibilityLabel("下次连接预选")
            }
        }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
    }

    private func memberRow(_ member: CatalogMember) -> some View {
        HStack {
            if group.selectable {
                Button { Task { await preselection.queue(group: group.name, node: member.name) } } label: { memberLabel(member) }
                    .buttonStyle(.plain).accessibilityLabel("预选 \(member.name)")
                    .disabled(!preselection.canQueue || preselection.profileID != prepared.snapshot.profileID)
            } else { memberLabel(member) }
            if member.isGroup, let nested = prepared.catalog?.groups.first(where: { $0.name == member.name }) {
                NavigationLink {
                    OfflineCatalogGroupView(prepared: prepared, group: nested, collection: collection, preselection: preselection)
                } label: { Image(systemName: "chevron.right") }
                    .accessibilityLabel("打开离线策略组 \(member.name)")
            }
            let favorite = NodeFavorite(group: group.name, node: member.name, kind: member.type)
            let saved = collection.snapshot?.contains(favorite) == true
            Button { Task { await collection.apply(.favorite(favorite, enabled: !saved)) } } label: {
                Image(systemName: saved ? "star.fill" : "star")
            }.buttonStyle(.borderless).frame(minWidth: 44, minHeight: 44)
                .accessibilityLabel("\(saved ? "取消收藏" : "收藏") \(member.name)")
                .disabled(!canEdit)
        }.padding(.vertical, 4)
    }

    var body: some View {
        List {
            Section {
                Text("仅显示准备时的配置，不显示当前连接状态。").font(.footnote).foregroundStyle(.secondary)
                LabeledContent("策略", value: group.type)
                if !group.defaultSelection.isEmpty { LabeledContent("配置默认节点", value: group.defaultSelection) }
                if let choice = queuedChoice {
                    LabeledContent("下次连接节点", value: choice.node)
                        .accessibilityElement(children: .ignore).accessibilityLabel("下次连接节点")
                        .accessibilityValue(choice.node).accessibilityIdentifier("queued-node")
                }
                if !group.selectable { Text("此策略组由内核自动选择，无需手动预选。").font(.footnote).foregroundStyle(.secondary) }
                if preselection.stale {
                    Text("旧预选与当前准备版本不同，尚未应用。").font(.footnote).foregroundStyle(.secondary)
                }
                if preselection.pending != nil {
                    Button("清除全部预选") { Task { await preselection.clear() } }.disabled(!preselection.canClear)
                }
                Button(collection.snapshot?.pins.contains(where: { $0.name == group.name }) == true ? "取消固定" : "固定策略组") {
                    Task { await collection.apply(.pin(PinnedNodeGroup(name: group.name, kind: group.type),
                        enabled: collection.snapshot?.pins.contains(where: { $0.name == group.name }) != true)) }
                }.disabled(!canEdit)
            }
            Section("节点") {
                ForEach(Array(group.members.enumerated()).filter { query.isEmpty || $0.element.name.localizedCaseInsensitiveContains(query) }, id: \.offset) { _, member in
                    memberRow(member)
                }
            }
            if let failure = collection.failure { Section { Text(failure).foregroundStyle(.secondary) } }
            if let failure = preselection.failure { Section { Text(failure).foregroundStyle(.secondary) } }
        }.navigationTitle(group.name)
            .searchable(text: $query, prompt: "搜索节点")
    }
}
