import SwiftUI

struct NodeListView: View {
    @Bindable var controller: NodeController
    @Bindable var collection: NodeCollectionController
    @Bindable var offline: OfflineCatalogController
    @Bindable var preselection: PreselectionController
    let profileID: UUID?
    let profileRevisionID: UUID?
    var tunnelIsActive = false
    var synthetic = false
    @State private var query = ""

    private var favorites: [NodeFavorite] { collection.profileID == profileID ? collection.snapshot?.favorites ?? [] : [] }
    private var pins: [PinnedNodeGroup] { collection.profileID == profileID ? collection.snapshot?.pins ?? [] : [] }

    var body: some View {
        List {
            #if DEBUG && targetEnvironment(simulator)
            if SyntheticLibraryFeedback.enabled { SyntheticLibraryFeedbackControls() }
            #endif
            if synthetic { Section { Text("合成配置测试，不建立系统隧道。").foregroundStyle(.secondary) } }
            connectionSection
            offlineSection
            favoritesSection
            pinsSection
            runtimeGroupsSection
            if controller.loading || collection.loading { ProgressView("正在读取节点资料") }
            if let failure = controller.failure { Section { Text(failure).foregroundStyle(.secondary) } }
            if let failure = collection.failure { Section { Text(failure).foregroundStyle(.secondary) } }
        }
        .navigationTitle("节点")
        .searchable(text: $query, prompt: "搜索策略组与收藏")
        .toolbar {
            #if os(iOS)
            if !favorites.isEmpty || !pins.isEmpty {
                EditButton().disabled(!query.isEmpty || !collection.canEdit).accessibilityIdentifier("edit-node-collection")
            }
            #endif
        }
        .refreshable {
            await collection.bind(profileID)
            await offline.bind(profileID)
            if controller.session != nil { await controller.reload(query: query) }
        }
        .task(id: (profileID?.uuidString ?? "") + (profileRevisionID?.uuidString ?? "")) {
            await collection.bind(profileID)
            await offline.bind(profileID)
        }
        .task(id: (controller.session?.sessionID?.uuidString ?? "") + query) {
            guard controller.session != nil else { return }
            do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
            await controller.reload(query: query)
        }
    }

    private var visibleGroups: [ProxyGroupSummary] {
        controller.groups.filter { group in !group.hidden && !pins.contains(where: { $0.name == group.name }) }
    }

    @ViewBuilder private var connectionSection: some View {
        if controller.session == nil {
            Section {
                ContentUnavailableView(profileID == nil ? "先选择一份配置" : tunnelIsActive ? "等待运行节点" : "尚未连接", systemImage: "network",
                    description: Text(profileID == nil ? "导入并选择配置后，可在这里管理节点。" : tunnelIsActive ? "会话尚未确认。可先查看准备记录，运行节点需等待扩展回报。" : "可整理这份配置的收藏与固定记录。连接后可选择节点和测试延迟。"))
            }
        } else {
            if let notice = controller.restorationNotice { Section { Text(notice).foregroundStyle(.secondary) } }
            if let notice = controller.persistenceNotice { Section { Text(notice).foregroundStyle(.secondary) } }
            if let count = controller.session?.restoration?.preselection?.appliedChoices, count > 0 {
                Section { Text("本次启动已应用 \(count) 个离线预选。").font(.footnote).foregroundStyle(.secondary) }
            }
            Section("分流模式") {
                Picker("模式", selection: Binding(get: { controller.mode }, set: { mode in
                    if let mode { Task { await controller.setMode(mode) } }
                })) {
                    Text("读取中").tag(nil as ProxyMode?)
                    ForEach(ProxyMode.allCases, id: \.self) { Text($0.title).tag(Optional($0)) }
                }.accessibilityIdentifier("proxy-mode").disabled(controller.mutating || controller.loading)
                if controller.mode == .direct && !synthetic {
                    Text("直连模式仍保持系统隧道连接。").font(.footnote).foregroundStyle(.secondary)
                }
            }
        }
    }

    @ViewBuilder private var offlineSection: some View {
        if controller.session == nil, profileID != nil {
            Section("离线目录") {
                NavigationLink {
                    OfflineNodeCatalogView(offline: offline, collection: collection, preselection: preselection)
                } label: {
                    Label(offline.prepared == nil ? "准备节点目录" : "查看准备好的节点", systemImage: "list.bullet")
                }.accessibilityIdentifier("open-offline-catalog")
                if offline.loading { ProgressView("正在读取准备记录") }
            }
        }
    }

    @ViewBuilder private var favoritesSection: some View {
        if !favorites.isEmpty {
            Section {
                ForEach(favorites.filter { matches($0.node) || matches($0.group) }) { item in
                    savedFavorite(item)
                }.onMove { moveFavorites($0, to: $1) }
            } header: { Text("收藏") } footer: {
                Text("打开后确认节点是否仍在配置中。").font(.footnote)
            }
        }
    }

    @ViewBuilder private var pinsSection: some View {
        if !pins.isEmpty {
            Section("固定") {
                ForEach(pins.filter { matches($0.name) }) { pin in
                    savedPin(pin)
                }.onMove { movePins($0, to: $1) }
            }
        }
    }

    @ViewBuilder private var runtimeGroupsSection: some View {
        if controller.session != nil {
            Section("策略组") {
                ForEach(controller.groups.filter { group in !group.hidden && !pins.contains(where: { $0.name == group.name }) }) { group in
                    groupLink(group).contextMenu {
                        Button("固定策略组", systemImage: "pin") {
                            Task { await collection.apply(.pin(PinnedNodeGroup(name: group.name, kind: group.type), enabled: true)) }
                        }.disabled(!collection.canEdit)
                    }
                }
                if controller.nextGroupsOffset != nil {
                    Button("载入更多策略组") { Task { await controller.loadMoreGroups() } }.disabled(controller.loading)
                }
            }
        }
    }

    private func matches(_ name: String) -> Bool { query.isEmpty || name.localizedCaseInsensitiveContains(query) }

    private func groupLink(_ group: ProxyGroupSummary) -> some View {
        NavigationLink { GroupMembersView(controller: controller, collection: collection, initialGroup: group, synthetic: synthetic) } label: {
            VStack(alignment: .leading, spacing: 4) {
                Text(group.name).font(.headline)
                Text(group.selected.isEmpty ? group.typeTitle : "\(group.typeTitle) · \(group.selected)")
                    .font(.subheadline).foregroundStyle(.secondary)
            }.padding(.vertical, 4)
        }.accessibilityIdentifier("group-row-" + group.name)
    }

    private func savedFavorite(_ item: NodeFavorite) -> some View {
        Group {
            if controller.session != nil {
                NavigationLink {
                    GroupMembersView(controller: controller, collection: collection,
                                     initialGroup: placeholder(item.group, kind: "待确认"), synthetic: synthetic,
                                     requestedFavorite: item)
                } label: { favoriteLabel(item) }
            } else { favoriteLabel(item) }
        }
        .accessibilityIdentifier("favorite-row-" + item.id)
        .contextMenu {
            Button("取消收藏", systemImage: "star.slash") { Task { await collection.apply(.favorite(item, enabled: false)) } }
            Button("上移") { moveFavorite(item, by: -1) }.disabled(favorites.first?.id == item.id)
            Button("下移") { moveFavorite(item, by: 1) }.disabled(favorites.last?.id == item.id)
        }.disabled(collection.saving)
    }

    private func favoriteLabel(_ item: NodeFavorite) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(item.node).font(.headline)
            Text("\(item.group) · \(item.kind)").font(.subheadline).foregroundStyle(.secondary)
        }.padding(.vertical, 4)
    }

    private func savedPin(_ pin: PinnedNodeGroup) -> some View {
        Group {
            if controller.session != nil {
                groupLink(controller.groups.first(where: { $0.name == pin.name }) ?? placeholder(pin.name, kind: pin.kind))
            } else {
                Label(pin.name, systemImage: "pin").padding(.vertical, 4)
            }
        }.contextMenu {
            Button("取消固定", systemImage: "pin.slash") { Task { await collection.apply(.pin(pin, enabled: false)) } }
            Button("上移") { movePin(pin, by: -1) }.disabled(pins.first?.id == pin.id)
            Button("下移") { movePin(pin, by: 1) }.disabled(pins.last?.id == pin.id)
        }.disabled(collection.saving)
    }

    private func placeholder(_ name: String, kind: String) -> ProxyGroupSummary {
        ProxyGroupSummary(name: name, type: kind, selected: "", selectable: false, memberCount: 0)
    }

    private func moveFavorites(_ offsets: IndexSet, to destination: Int) {
        guard query.isEmpty else { return }
        var ids = favorites.map(\.id); ids.move(fromOffsets: offsets, toOffset: destination)
        Task { await collection.apply(.reorderFavorites(ids)) }
    }
    private func movePins(_ offsets: IndexSet, to destination: Int) {
        guard query.isEmpty else { return }
        var ids = pins.map(\.id); ids.move(fromOffsets: offsets, toOffset: destination)
        Task { await collection.apply(.reorderPins(ids)) }
    }
    private func moveFavorite(_ item: NodeFavorite, by offset: Int) {
        guard let index = favorites.firstIndex(of: item), favorites.indices.contains(index + offset) else { return }
        var ids = favorites.map(\.id); ids.swapAt(index, index + offset)
        Task { await collection.apply(.reorderFavorites(ids)) }
    }
    private func movePin(_ item: PinnedNodeGroup, by offset: Int) {
        guard let index = pins.firstIndex(of: item), pins.indices.contains(index + offset) else { return }
        var ids = pins.map(\.id); ids.swapAt(index, index + offset)
        Task { await collection.apply(.reorderPins(ids)) }
    }
}
