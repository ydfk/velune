import SwiftUI

struct NodeListView: View {
    @Bindable var controller: NodeController
    @Bindable var collection: NodeCollectionController
    @Bindable var offline: OfflineCatalogController
    @Bindable var preselection: PreselectionController
    let profileID: UUID?
    @Environment(VeluneAppModel.self) private var model
    @State private var filter = StrategyFilter.all
    var tunnelIsActive = false
    var synthetic = false
    @State private var query = ""
    @State private var delaySortEnabled = false
    @State private var nodeDelays: [String: GroupDelayBadge] = [:]
    @State private var testingNames: Set<String> = []
    @State private var groupTestTask: Task<Void, Never>?
    @State private var activeGroup: ProxyGroupSummary?
    @State private var activeFavorite: NodeFavorite?
    @State private var activeFavoriteGroup: ProxyGroupSummary?
    @State private var activeOfflineGroup: CatalogGroup?
    @State private var activeOfflinePrepared: PreparedProfile?
    @State private var activeOfflineQuery = ""

    private var favorites: [NodeFavorite] { collection.profileID == profileID ? collection.snapshot?.favorites ?? [] : [] }
    private var pins: [PinnedNodeGroup] { collection.profileID == profileID ? collection.snapshot?.pins ?? [] : [] }

    var body: some View {
        #if os(macOS)
        MacNodesView(
            controller: controller,
            collection: collection,
            offline: offline,
            preselection: preselection,
            profileID: profileID,
            tunnelIsActive: tunnelIsActive,
            synthetic: synthetic
        )
        #else
        List {
            #if DEBUG && targetEnvironment(simulator)
            if SyntheticLibraryFeedback.enabled { SyntheticLibraryFeedbackControls() }
            #endif
            if synthetic { Section { Text("合成配置测试，不建立系统隧道。").foregroundStyle(.secondary) } }
            connectionSection
            favoritesSection
            pinsSection
            if controller.session != nil || offline.prepared?.catalog != nil {
                EmptyView()
            }
            offlineSection
            runtimeGroupsSection
            if controller.loading || collection.loading { ProgressView("正在读取代理资料") }
            if let failure = controller.failure { Section { Text(failure).foregroundStyle(.secondary) } }
            if let failure = collection.failure { Section { Text(failure).foregroundStyle(.secondary) } }
        }
        .veluneTopBarTitle("代理")
        .searchable(text: $query, prompt: controller.session == nil ? "搜索策略组、代理与收藏" : "搜索策略组与收藏")
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                Button {
                    delaySortEnabled.toggle()
                } label: {
                    Image(systemName: "arrow.up.arrow.down")
                        .foregroundStyle(delaySortEnabled ? Color.green : Color.primary)
                }
                .accessibilityLabel(delaySortEnabled ? "关闭按延迟排序" : "开启按延迟排序")
                .accessibilityIdentifier("delay-sort-toggle")

                if controller.session != nil {
                    Button {
                        if !testingNames.isEmpty {
                            groupTestTask?.cancel()
                        } else {
                            groupTestTask = Task { await testAllVisibleGroups() }
                        }
                    } label: {
                        if !testingNames.isEmpty {
                            HStack(spacing: 3) {
                                ProgressView().controlSize(.mini)
                                Text("\(testingNames.count)")
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                        } else {
                            Image(systemName: "bolt.fill")
                        }
                    }
                    .accessibilityLabel(testingNames.isEmpty ? "一键测速全部策略组" : "取消测速")
                }

                if !favorites.isEmpty || !pins.isEmpty {
                    Menu {
                        EditButton()
                            .disabled(!query.isEmpty || !collection.canEdit)
                            .accessibilityIdentifier("edit-node-collection")
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                    .accessibilityLabel("管理收藏与固定")
                }
            }
        }
        .sheet(item: $activeGroup) { group in
            ProxyGroupSheetView(
                controller: controller,
                collection: collection,
                initialGroup: group,
                synthetic: synthetic,
                delaySortEnabled: $delaySortEnabled,
                sharedDelays: $nodeDelays,
                onSelected: { groupName, nodeName in
                    propagateGroupSelection(groupName: groupName, nodeName: nodeName)
                }
            )
            .presentationDetents([.fraction(0.82), .large])
            .presentationDragIndicator(.visible)
        }
        .sheet(item: $activeFavoriteGroup) { group in
            ProxyGroupSheetView(
                controller: controller,
                collection: collection,
                initialGroup: group,
                synthetic: synthetic,
                requestedFavorite: activeFavorite,
                delaySortEnabled: $delaySortEnabled,
                sharedDelays: $nodeDelays,
                onSelected: { groupName, nodeName in
                    propagateGroupSelection(groupName: groupName, nodeName: nodeName)
                }
            )
            .presentationDetents([.fraction(0.82), .large])
            .presentationDragIndicator(.visible)
        }
        .sheet(item: $activeOfflineGroup) { group in
            if let prepared = activeOfflinePrepared ?? offline.prepared {
                OfflineGroupSheetView(
                    prepared: prepared,
                    group: group,
                    collection: collection,
                    preselection: preselection,
                    query: activeOfflineQuery
                )
                .presentationDetents([.fraction(0.82), .large])
                .presentationDragIndicator(.visible)
            }
        }
        .refreshable {
            await collection.bind(profileID)
            if controller.session == nil { await offline.bind(profileID) }
            else { await controller.reloadAll(query: query) }
        }
        .task(id: (controller.session?.sessionID?.uuidString ?? "") + query) {
            guard controller.session != nil else { return }
            do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
            await controller.reloadAll(query: query)
        }
        .onChange(of: controller.session?.sessionID) { _, _ in
            groupTestTask?.cancel()
            nodeDelays = [:]
            testingNames = []
        }
        .onDisappear { groupTestTask?.cancel() }
        #endif
    }

    private var visibleGroups: [ProxyGroupSummary] {
        // 对齐 Clash Mi：非全局模式隐藏内建 GLOBAL 组并严格保留 YAML proxy-groups 原始顺序。
        controller.groups.filter { group in
            !group.hidden
                && (controller.mode == .global || group.name != "GLOBAL")
                && !pins.contains(where: { $0.name == group.name })
        }
    }

    @ViewBuilder private var connectionSection: some View {
        if controller.session == nil {
            if profileID == nil {
                ContentUnavailableView {
                    Label("先选择一份配置", systemImage: "network")
                } description: { Text("导入后即可浏览策略组、收藏和预选节点。") } actions: {
                    Button("导入配置") { model.presentImport() }.buttonStyle(.borderedProminent)
                }.frame(maxWidth: .infinity)
            } else if tunnelIsActive {
                ProgressView("正在确认运行节点")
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
            OfflineGroupSections(
                offline: offline,
                collection: collection,
                preselection: preselection,
                query: query,
                filter: filter,
                delaySortEnabled: $delaySortEnabled,
                onSelectGroup: { prepared, group, groupQuery in
                    activeOfflinePrepared = prepared
                    activeOfflineQuery = groupQuery
                    activeOfflineGroup = group
                }
            )
        }
    }

    @ViewBuilder private var favoritesSection: some View {
        if !favorites.isEmpty {
            Section {
                ForEach(favorites.filter { matches($0.node) || matches($0.group) }) { item in
                    savedFavorite(item)
                }.onMove { moveFavorites($0, to: $1) }
            } header: { Text("收藏") }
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
                ForEach(visibleGroups) { group in
                    groupRowButton(group).contextMenu {
                        Button("固定策略组", systemImage: "pin") {
                            Task { await collection.apply(.pin(PinnedNodeGroup(name: group.name, kind: group.type), enabled: true)) }
                        }.disabled(!collection.canEdit)
                        Button("测速此策略组", systemImage: "bolt.fill") {
                            Task { await testSingleGroup(group) }
                        }.disabled(group.selected.isEmpty || testingNames.contains(group.name))
                    }
                }
                if visibleGroups.isEmpty && controller.nextGroupsOffset == nil && !controller.loading && controller.failure == nil {
                    Text("没有符合条件的策略组").foregroundStyle(.secondary)
                }
                if controller.nextGroupsOffset != nil {
                    Button("载入更多策略组") { Task { await controller.loadMoreGroups() } }.disabled(controller.loading)
                }
            }
        }
    }

    private func matches(_ name: String) -> Bool { query.isEmpty || name.localizedCaseInsensitiveContains(query) }

    private func groupRowButton(_ group: ProxyGroupSummary) -> some View {
        let badge = resolveGroupDelay(for: group)
        let isMeasuring = testingNames.contains(group.name) || badge?.isMeasuring == true
        return Button {
            activeGroup = group
        } label: {
            StrategyRow(
                name: group.name,
                manual: group.selectable,
                detail: group.selected,
                count: group.memberCount,
                kind: group.type,
                delayText: badge?.text,
                delayColor: badge?.color ?? .secondary,
                isMeasuring: isMeasuring,
                showsChevron: true,
                onTapDelay: group.selected.isEmpty ? nil : {
                    Task { await testSingleGroup(group) }
                }
            )
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("group-row-" + group.name)
    }

    /// 对齐 Clash Mi getGroupDelay：按选中链路向下解析已知延迟，避免切换后父组延迟失真。
    private func resolveGroupDelay(for group: ProxyGroupSummary) -> GroupDelayBadge? {
        var current = group.name
        var visited = Set<String>()
        let groupMap = Dictionary(uniqueKeysWithValues: controller.groups.map { ($0.name, $0) })
        while visited.insert(current).inserted {
            if let direct = nodeDelays[current] {
                return direct
            }
            if let targetGroup = groupMap[current], !targetGroup.selected.isEmpty {
                if let selectedDelay = nodeDelays[targetGroup.selected] {
                    return selectedDelay
                }
                current = targetGroup.selected
            } else {
                break
            }
        }
        return nil
    }

    private func propagateGroupSelection(groupName: String, nodeName: String) {
        if let nodeDelay = nodeDelays[nodeName] {
            nodeDelays[groupName] = nodeDelay
        } else {
            nodeDelays.removeValue(forKey: groupName)
        }
        // 刷新引用该子组的父组延迟映射
        for group in controller.groups where group.selected == groupName {
            if let updated = nodeDelays[groupName] {
                nodeDelays[group.name] = updated
            } else {
                nodeDelays.removeValue(forKey: group.name)
            }
        }
        model.publishWidgetSnapshot()
    }

    private func testSingleGroup(_ group: ProxyGroupSummary) async {
        guard let session = controller.session, !group.selected.isEmpty else { return }
        testingNames.insert(group.name)
        nodeDelays[group.name] = .measuring
        defer { testingNames.remove(group.name) }
        do {
            let result = try await controller.measure(group: group.name, node: group.selected)
            guard controller.session == session else { return }
            let badge = GroupDelayBadge.measured(result.durationMilliseconds)
            nodeDelays[group.name] = badge
            nodeDelays[group.selected] = badge
        } catch is CancellationError {
            nodeDelays.removeValue(forKey: group.name)
        } catch {
            guard controller.session == session else { return }
            nodeDelays[group.name] = .failed
        }
    }

    private func testAllVisibleGroups() async {
        guard let session = controller.session else { return }
        let targets = controller.groups.filter { !$0.hidden && !$0.selected.isEmpty }
        guard !targets.isEmpty else { return }
        testingNames = Set(targets.map(\.name))
        defer {
            testingNames.removeAll()
            groupTestTask = nil
            for name in nodeDelays.keys where nodeDelays[name]?.isMeasuring == true {
                nodeDelays.removeValue(forKey: name)
            }
        }
        await withTaskGroup(of: (String, String, GroupDelayBadge).self) { tasks in
            var next = 0
            @MainActor func submit(_ group: ProxyGroupSummary) {
                nodeDelays[group.name] = .measuring
                tasks.addTask { [controller] in
                    do {
                        let result = try await controller.measure(group: group.name, node: group.selected)
                        return (group.name, group.selected, .measured(result.durationMilliseconds))
                    } catch {
                        return (group.name, group.selected, .failed)
                    }
                }
            }
            while next < min(5, targets.count) { submit(targets[next]); next += 1 }
            while let result = await tasks.next() {
                guard !Task.isCancelled, controller.session == session else { tasks.cancelAll(); return }
                testingNames.remove(result.0)
                nodeDelays[result.0] = result.2
                if case .measured = result.2 {
                    nodeDelays[result.1] = result.2
                }
                if next < targets.count { submit(targets[next]); next += 1 }
            }
        }
    }

    private func savedFavorite(_ item: NodeFavorite) -> some View {
        Group {
            if controller.session != nil {
                Button {
                    activeFavorite = item
                    activeFavoriteGroup = controller.groups.first(where: { $0.name == item.group }) ?? placeholder(item.group, kind: item.kind)
                } label: { favoriteLabel(item) }
                    .buttonStyle(.plain)
            } else if let prepared = offline.prepared, let group = prepared.catalog?.groups.first(where: { $0.name == item.group }) {
                NavigationLink {
                    OfflineCatalogGroupView(prepared: prepared, group: group, collection: collection,
                                            preselection: preselection, query: item.node)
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
        VStack(alignment: .leading, spacing: 2) {
            Text(item.node).font(.subheadline.weight(.medium))
            Text("\(item.group) · \(item.kind)").font(.caption2).foregroundStyle(.secondary)
        }.padding(.vertical, 2)
    }

    private func savedPin(_ pin: PinnedNodeGroup) -> some View {
        Group {
            if controller.session != nil {
                groupRowButton(controller.groups.first(where: { $0.name == pin.name }) ?? placeholder(pin.name, kind: pin.kind))
            } else if let prepared = offline.prepared, let group = prepared.catalog?.groups.first(where: { $0.name == pin.name }) {
                NavigationLink {
                    OfflineCatalogGroupView(prepared: prepared, group: group, collection: collection, preselection: preselection)
                } label: { Label(pin.name, systemImage: "pin.fill") }
            } else {
                Label(pin.name, systemImage: "pin").padding(.vertical, 2)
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

enum StrategyFilter: String, CaseIterable {
    case all = "全部", manual = "手动", automatic = "自动"
    func matches(_ selectable: Bool) -> Bool { self == .all || (self == .manual) == selectable }
}

enum GroupDelayBadge: Sendable, Equatable {
    case measuring, measured(UInt16), failed

    var isMeasuring: Bool {
        if case .measuring = self { return true }
        return false
    }

    var milliseconds: UInt16? {
        if case .measured(let value) = self { return value }
        return nil
    }

    var text: String {
        switch self {
        case .measuring: "…"
        case .measured(let value): "\(value) ms"
        case .failed: "超时"
        }
    }

    /// 对齐 Clash Mi 延迟着色阈值：< 800ms 亮绿，800..<1500ms 主色，>= 1500ms 或超时红色。
    var color: Color {
        switch self {
        case .measuring: .secondary
        case .measured(let value):
            value < 800 ? .green : (value < 1500 ? .primary : .red)
        case .failed: .red
        }
    }
}

struct StrategyRow: View {
    @ScaledMetric(relativeTo: .subheadline) private var iconWidth = 17
    let name: String
    let manual: Bool
    let detail: String
    let count: Int
    let kind: String
    var delayText: String?
    var delayColor: Color = .secondary
    var isMeasuring = false
    var showsChevron = false
    var onTapDelay: (() -> Void)?

    var body: some View {
        // 对齐 Clash Mi 紧凑行：左侧图标+组名与策略/延迟，右侧紧贴当前选中节点名与箭头。
        HStack(alignment: .center, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .center, spacing: 5) {
                    Image(systemName: manual ? "arrow.right.circle.fill" : "arrow.triangle.2.circlepath.circle.fill")
                        .font(.system(size: 14))
                        .foregroundStyle(Color("VeluneAccent"))
                        .frame(width: iconWidth, alignment: .center)
                        .accessibilityHidden(true)
                    Text(name)
                        .font(.subheadline.weight(.medium))
                        .lineLimit(1)
                }
                HStack(alignment: .center, spacing: 4) {
                    Text(kind)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    if isMeasuring {
                        ProgressView()
                            .controlSize(.mini)
                    } else if let delayText {
                        if let onTapDelay {
                            Button(action: onTapDelay) {
                                Text("(\(delayText))")
                                    .font(.caption2.monospacedDigit().weight(.medium))
                                    .foregroundStyle(delayColor)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("重新测试 \(name) 延迟")
                        } else {
                            Text("(\(delayText))")
                                .font(.caption2.monospacedDigit().weight(.medium))
                                .foregroundStyle(delayColor)
                        }
                    } else {
                        Text("· \(count)")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.tertiary)
                            .accessibilityLabel("\(count) 个成员")
                    }
                }
                .padding(.leading, iconWidth + 5)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            HStack(spacing: 4) {
                if !detail.isEmpty {
                    Text(detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                if showsChevron {
                    Image(systemName: "chevron.right")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.tertiary)
                        .accessibilityHidden(true)
                }
            }
            .frame(maxWidth: 155, alignment: .trailing)
        }
        .padding(.vertical, 1)
        .contentShape(Rectangle())
        .listRowInsets(EdgeInsets(top: 5, leading: 14, bottom: 5, trailing: 12))
    }
}
