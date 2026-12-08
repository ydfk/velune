import SwiftUI

struct OfflineNodeCatalogView: View {
    @Bindable var offline: OfflineCatalogController
    @Bindable var collection: NodeCollectionController
    @State private var query = ""

    var body: some View {
        List {
            Section {
                Text("这是准备时的配置目录，不代表当前连接。节点选择与测速请在连接后操作。")
                    .font(.footnote).foregroundStyle(.secondary)
                if let prepared = offline.prepared {
                    LabeledContent("准备时间") { Text(prepared.preparedAt, format: .dateTime.year().month().day().hour().minute()) }
                }
                Button(offline.prepared == nil ? "准备节点目录" : "重新准备") { Task { await offline.refresh() } }
                    .disabled(offline.preparing || offline.loading || offline.profileID == nil).accessibilityIdentifier("prepare-offline-catalog")
            }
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
                                OfflineCatalogGroupView(prepared: prepared, group: group, collection: collection)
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
    }
}

struct OfflineCatalogGroupView: View {
    let prepared: PreparedProfile
    let group: CatalogGroup
    @Bindable var collection: NodeCollectionController
    @State private var query = ""

    private var canEdit: Bool { collection.canEdit && collection.profileID == prepared.snapshot.profileID }

    var body: some View {
        List {
            Section {
                Text("仅显示准备时的配置，不显示当前连接状态。").font(.footnote).foregroundStyle(.secondary)
                LabeledContent("策略", value: group.type)
                if !group.defaultSelection.isEmpty { LabeledContent("配置默认节点", value: group.defaultSelection) }
                Button(collection.snapshot?.pins.contains(where: { $0.name == group.name }) == true ? "取消固定" : "固定策略组") {
                    Task { await collection.apply(.pin(PinnedNodeGroup(name: group.name, kind: group.type),
                        enabled: collection.snapshot?.pins.contains(where: { $0.name == group.name }) != true)) }
                }.disabled(!canEdit)
            }
            Section("节点") {
                ForEach(Array(group.members.enumerated()).filter { query.isEmpty || $0.element.name.localizedCaseInsensitiveContains(query) }, id: \.offset) { _, member in
                    HStack {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(member.name).font(.headline)
                            Text(member.type).font(.caption).foregroundStyle(.secondary)
                        }.frame(maxWidth: .infinity, alignment: .leading)
                        if member.isGroup, let nested = prepared.catalog?.groups.first(where: { $0.name == member.name }) {
                            NavigationLink {
                                OfflineCatalogGroupView(prepared: prepared, group: nested, collection: collection)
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
            }
            if let failure = collection.failure { Section { Text(failure).foregroundStyle(.secondary) } }
        }.navigationTitle(group.name)
            .searchable(text: $query, prompt: "搜索节点")
    }
}
