#if os(macOS)
import SwiftUI

/// macOS 桌面端节点视图：参考 Clash Verge Rev，采用纵向手风琴策略组（严格遵循配置原序）+ 多列紧凑节点卡片网格。
struct MacNodesView: View {
    @Bindable var controller: NodeController
    @Bindable var collection: NodeCollectionController
    @Bindable var offline: OfflineCatalogController
    @Bindable var preselection: PreselectionController
    let profileID: UUID?
    var tunnelIsActive = false
    var synthetic = false
    @Environment(VeluneAppModel.self) private var model

    @State private var filter = StrategyFilter.all
    @State private var query = ""
    @State private var favoritesOnly = false
    @State private var expandedGroups: Set<String> = []
    @State private var hasInitializedExpansion = false
    @State private var globalSortOrder: NodeSortOrder = .configuration
    @State private var liveMembersByGroup: [String: [ProxyMemberSummary]] = [:]
    @State private var liveGroupDetails: [String: ProxyGroupSummary] = [:]
    @State private var liveNextOffsetByGroup: [String: Int] = [:]
    @State private var loadingGroups: Set<String> = []
    @State private var errorsByGroup: [String: String] = [:]
    @State private var delaysByGroup: [String: [String: MacDelayState]] = [:]
    @State private var measurementSession: UUID?
    @State private var batchTasks: [String: Task<Void, Never>] = [:]
    @State private var batchProgress: [String: (done: Int, total: Int)] = [:]

    private var isLive: Bool { controller.session != nil }
    private var pins: [PinnedNodeGroup] { collection.profileID == profileID ? (collection.snapshot?.pins ?? []) : [] }
    private var favorites: [NodeFavorite] { collection.profileID == profileID ? (collection.snapshot?.favorites ?? []) : [] }
    private var collectionReady: Bool { collection.canEdit && collection.profileID == profileID }

    private var offlineEffectiveMode: ProxyMode {
        if let prepared = offline.prepared, let catalog = prepared.catalog {
            let ready = preselection.profileID == prepared.snapshot.profileID && !preselection.stale
            return (ready ? (preselection.pending?.mode ?? preselection.preferences?.mode) : nil)
                ?? ProxyMode(rawValue: catalog.mode) ?? .rule
        }
        return .rule
    }

    private var liveVisibleGroups: [ProxyGroupSummary] {
        let base = controller.groups.filter { !$0.hidden && filter.matches($0.selectable) }
        guard !query.isEmpty else { return base }
        return base.filter { group in
            matches(group.name) || (liveMembersByGroup[group.name]?.contains { matches($0.name) } ?? false)
        }
    }

    private var offlineVisibleGroups: [CatalogGroup] {
        guard let catalog = offline.prepared?.catalog else { return [] }
        let filtered = catalog.groups.filter { !$0.hidden && filter.matches($0.selectable) }
        let ordered = offlineEffectiveMode == .global
            ? filtered.sorted { $0.name == "GLOBAL" && $1.name != "GLOBAL" }
            : filtered
        guard !query.isEmpty else { return ordered }
        return ordered.filter { group in
            matches(group.name) || group.members.contains { matches($0.name) }
        }
    }

    private var allVisibleGroupNames: [String] {
        isLive ? liveVisibleGroups.map(\.name) : offlineVisibleGroups.map(\.name)
    }

    private var allExpanded: Bool {
        let names = allVisibleGroupNames
        return !names.isEmpty && names.allSatisfy { expandedGroups.contains($0) }
    }

    var body: some View {
        VStack(spacing: 0) {
            if profileID == nil && !isLive {
                ContentUnavailableView {
                    Label("先选择一份配置", systemImage: "network")
                } description: {
                    Text("导入或选择配置后即可展开策略组并一键切换节点。")
                } actions: {
                    Button("导入配置") { model.presentImport() }.buttonStyle(.borderedProminent)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                toolbarStrip
                Divider()
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        if synthetic {
                            Text("合成配置测试，不建立系统隧道。")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        if isLive, let notice = controller.persistenceNotice ?? controller.restorationNotice {
                            Text(notice).font(.caption).foregroundStyle(.secondary)
                        }
                        if !favorites.isEmpty {
                            favoritesStrip
                        }
                        if !isLive, preselection.pending != nil {
                            offlinePreselectionBanner
                        }
                        if isLive {
                            ForEach(liveVisibleGroups) { group in
                                liveGroupAccordion(liveGroupDetails[group.name] ?? group)
                            }
                            if controller.loading && liveVisibleGroups.isEmpty {
                                ProgressView("正在读取策略组…").padding(.vertical, 32).frame(maxWidth: .infinity)
                            } else if let failure = controller.failure {
                                Text(failure).foregroundStyle(.secondary).padding(.vertical, 16)
                            }
                        } else {
                            ForEach(offlineVisibleGroups) { group in
                                offlineGroupAccordion(group)
                            }
                            if offline.loading || offline.preparing {
                                ProgressView("正在读取节点…").padding(.vertical, 32).frame(maxWidth: .infinity)
                            } else if let failure = offline.failure {
                                Text(failure).foregroundStyle(.secondary).padding(.vertical, 16)
                            } else if offlineVisibleGroups.isEmpty {
                                ContentUnavailableView("没有可显示的策略组", systemImage: "network",
                                                       description: Text("请调整筛选条件，或点击刷新读取节点目录。"))
                                    .frame(maxWidth: .infinity, minHeight: 240)
                            }
                        }
                    }
                    .padding(16)
                    .frame(maxWidth: 1320, alignment: .leading)
                    .frame(maxWidth: .infinity, alignment: .top)
                }
            }
        }
        .navigationTitle("代理")
        .background(Color(nsColor: .windowBackgroundColor))
        .task(id: controller.session?.sessionID) {
            if measurementSession != controller.session?.sessionID {
                cancelAllBatchTasks()
                delaysByGroup = [:]
                liveMembersByGroup = [:]
                liveGroupDetails = [:]
                liveNextOffsetByGroup = [:]
                errorsByGroup = [:]
                hasInitializedExpansion = false
                measurementSession = controller.session?.sessionID
            }
            if isLive {
                await controller.reloadAll()
                initializeDefaultExpansionIfNeeded()
            }
        }
        .onChange(of: offline.prepared?.snapshot.revisionID) { _, _ in
            if !isLive {
                hasInitializedExpansion = false
                initializeDefaultExpansionIfNeeded()
            }
        }
        .onAppear {
            initializeDefaultExpansionIfNeeded()
        }
        .onDisappear { cancelAllBatchTasks() }
    }

    private var toolbarStrip: some View {
        HStack(spacing: 10) {
            if isLive {
                Picker("分流模式", selection: Binding(
                    get: { controller.mode ?? .rule },
                    set: { value in Task { await controller.setMode(value) } }
                )) {
                    ForEach(ProxyMode.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 176)
                .disabled(controller.mutating || controller.loading)
                .accessibilityIdentifier("proxy-mode")
            } else if offline.prepared?.catalog != nil {
                Picker("预选模式", selection: Binding(
                    get: { offlineEffectiveMode },
                    set: { value in Task { await preselection.queueMode(value) } }
                )) {
                    ForEach(ProxyMode.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 176)
                .disabled(!preselection.canQueue || preselection.stale)
            }

            TextField("搜索节点或策略组…", text: $query)
                .textFieldStyle(.roundedBorder)
                .frame(minWidth: 160, maxWidth: 260)

            Picker("策略类型", selection: $filter) {
                ForEach(StrategyFilter.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.menu)
            .labelsHidden()
            .frame(width: 82)
            .accessibilityIdentifier("strategy-filter")

            Menu {
                Picker("排序", selection: $globalSortOrder) {
                    Text("配置顺序").tag(NodeSortOrder.configuration)
                    Text("延迟优先").tag(NodeSortOrder.latency)
                    Text("名称排序").tag(NodeSortOrder.name)
                }
                Toggle("仅看收藏", isOn: $favoritesOnly)
            } label: {
                Label("排序", systemImage: "arrow.up.arrow.down")
            }
            .menuStyle(.borderlessButton)
            .fixedSize()

            Spacer(minLength: 8)

            Button(allExpanded ? "全部折叠" : "全部展开") {
                if allExpanded {
                    expandedGroups.removeAll()
                } else {
                    let names = allVisibleGroupNames
                    expandedGroups.formUnion(names)
                    if isLive {
                        for name in names where liveMembersByGroup[name] == nil {
                            Task { await loadLiveMembers(for: name) }
                        }
                    }
                }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(allVisibleGroupNames.isEmpty)

            Button {
                Task {
                    await collection.bind(profileID)
                    if isLive {
                        await controller.reloadAll()
                        for name in expandedGroups { await loadLiveMembers(for: name) }
                    } else {
                        await offline.refresh()
                    }
                }
            } label: {
                Image(systemName: "arrow.clockwise")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .help("刷新节点列表")
            .accessibilityIdentifier("prepare-offline-catalog")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.bar)
    }

    private var favoritesStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                Label("收藏", systemImage: "star.fill")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.orange)
                ForEach(favorites.filter { matches($0.node) || matches($0.group) }) { fav in
                    Button {
                        expandedGroups.insert(fav.group)
                        if isLive && liveMembersByGroup[fav.group] == nil {
                            Task { await loadLiveMembers(for: fav.group) }
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Text(fav.node).font(.caption.weight(.medium))
                            Text("· \(fav.group)").font(.caption2).foregroundStyle(.secondary)
                        }
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .background(Color(nsColor: .controlBackgroundColor), in: Capsule())
                        .overlay { Capsule().strokeBorder(.primary.opacity(0.08)) }
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.vertical, 2)
        }
    }

    private var offlinePreselectionBanner: some View {
        HStack(spacing: 10) {
            Image(systemName: "clock").foregroundStyle(.secondary)
            Text("离线预选会在下次连接时生效（运行后可测速）。").font(.caption).foregroundStyle(.secondary)
            Spacer()
            Button("清除全部预选") { Task { await preselection.clear() } }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(!preselection.canClear)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Color(nsColor: .controlBackgroundColor), in: .rect(cornerRadius: 10, style: .continuous))
    }

    private func liveGroupAccordion(_ group: ProxyGroupSummary) -> some View {
        let isExpanded = expandedGroups.contains(group.name)
        let isPinned = pins.contains(where: { $0.name == group.name })
        let testing = batchTasks[group.name] != nil
        let progress = batchProgress[group.name]

        return VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .center, spacing: 10) {
                Button {
                    withAnimation(.easeInOut(duration: 0.16)) {
                        if isExpanded {
                            expandedGroups.remove(group.name)
                        } else {
                            expandedGroups.insert(group.name)
                            if liveMembersByGroup[group.name] == nil {
                                Task { await loadLiveMembers(for: group.name) }
                            }
                        }
                    }
                } label: {
                    HStack(alignment: .center, spacing: 8) {
                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(.secondary)
                            .rotationEffect(.degrees(isExpanded ? 90 : 0))
                            .frame(width: 14)
                        Text(group.name).font(.headline)
                        Text(group.type)
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(.primary.opacity(0.06), in: Capsule())
                        if !group.selected.isEmpty {
                            Text(group.selected)
                                .font(.caption.weight(.medium))
                                .foregroundStyle(Color("VeluneAccent"))
                                .lineLimit(1)
                                .padding(.horizontal, 8).padding(.vertical, 2)
                                .background(Color("VeluneAccent").opacity(0.11), in: Capsule())
                        }
                        Text("\(group.memberCount)")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.tertiary)
                        Spacer(minLength: 4)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("group-row-" + group.name)

                if testing, let progress {
                    Text("\(progress.done)/\(progress.total)")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                    Button("取消") { batchTasks[group.name]?.cancel() }
                        .buttonStyle(.borderless)
                        .font(.caption)
                } else {
                    Button {
                        expandedGroups.insert(group.name)
                        batchTasks[group.name] = Task { await runBatchDelay(for: group.name) }
                    } label: {
                        Image(systemName: "bolt.fill")
                            .font(.caption)
                            .foregroundStyle(Color("VeluneAccent"))
                            .frame(width: 24, height: 24)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("测试本组延迟")
                }

                Button {
                    Task { await collection.apply(.pin(PinnedNodeGroup(name: group.name, kind: group.type), enabled: !isPinned)) }
                } label: {
                    Image(systemName: isPinned ? "pin.fill" : "pin")
                        .font(.caption)
                        .foregroundStyle(isPinned ? Color("VeluneAccent") : .secondary)
                        .frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!collectionReady)
                .help(isPinned ? "取消固定" : "固定策略组")
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)

            if isExpanded {
                Divider()
                VStack(alignment: .leading, spacing: 10) {
                    if let err = errorsByGroup[group.name] {
                        Text(err).font(.caption).foregroundStyle(.orange)
                    }
                    let members = liveMembersByGroup[group.name] ?? []
                    if loadingGroups.contains(group.name) && members.isEmpty {
                        ProgressView("正在加载节点…").controlSize(.small).padding(.vertical, 12)
                    } else {
                        let filtered = members.filter { member in
                            matches(member.name) && (!favoritesOnly || isFavorite(group: group.name, node: member.name, kind: member.type))
                        }
                        let groupDelays = delaysByGroup[group.name] ?? [:]
                        let measured = groupDelays.compactMapValues(\.milliseconds)
                        let orderedIndices = NodeDisplayOrder.indices(names: filtered.map(\.name), delays: measured, order: globalSortOrder)
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 185, maximum: 245), spacing: 8)], spacing: 8) {
                            ForEach(orderedIndices, id: \.self) { idx in
                                let member = filtered[idx]
                                let selected = group.selected == member.name
                                let fav = isFavorite(group: group.name, node: member.name, kind: member.type)
                                compactNodeCard(
                                    name: member.name,
                                    protocolType: member.type,
                                    supportsUDP: member.supportsUDP,
                                    isGroup: member.isGroup,
                                    selected: selected,
                                    favorite: fav,
                                    delay: groupDelays[member.name],
                                    selectable: group.selectable && !controller.mutating,
                                    onSelect: {
                                        if member.isGroup && !group.selectable {
                                            expandedGroups.insert(member.name)
                                            if liveMembersByGroup[member.name] == nil {
                                                Task { await loadLiveMembers(for: member.name) }
                                            }
                                        } else {
                                            Task { await selectLiveMember(group: group.name, node: member.name) }
                                        }
                                    },
                                    onToggleFavorite: collectionReady ? {
                                        let item = NodeFavorite(group: group.name, node: member.name, kind: member.type)
                                        Task { await collection.apply(.favorite(item, enabled: !fav)) }
                                    } : nil,
                                    onMeasure: {
                                        Task { await measureSingle(group: group.name, node: member.name) }
                                    }
                                )
                            }
                        }
                        if let nextOffset = liveNextOffsetByGroup[group.name] {
                            Button("载入更多节点") {
                                Task { await loadLiveMembers(for: group.name, startOffset: nextOffset, append: true) }
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .disabled(loadingGroups.contains(group.name))
                        }
                    }
                }
                .padding(12)
            }
        }
        .background(.background, in: .rect(cornerRadius: 12, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(.primary.opacity(0.08))
                .allowsHitTesting(false)
        }
    }

    private func offlineGroupAccordion(_ group: CatalogGroup) -> some View {
        let isExpanded = expandedGroups.contains(group.name)
        let queued = (offline.prepared.map { preselection.profileID == $0.snapshot.profileID && !preselection.stale } ?? false)
            ? preselection.pending?.selections[group.name] : nil
        let isPinned = pins.contains(where: { $0.name == group.name })

        return VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .center, spacing: 10) {
                Button {
                    withAnimation(.easeInOut(duration: 0.16)) {
                        if isExpanded { expandedGroups.remove(group.name) }
                        else { expandedGroups.insert(group.name) }
                    }
                } label: {
                    HStack(alignment: .center, spacing: 8) {
                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(.secondary)
                            .rotationEffect(.degrees(isExpanded ? 90 : 0))
                            .frame(width: 14)
                        Text(group.name).font(.headline)
                        Text(group.type)
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(.primary.opacity(0.06), in: Capsule())
                        let badgeText = queued.map { "预选：\($0.node)" } ?? group.defaultSelection
                        if !badgeText.isEmpty {
                            Text(badgeText)
                                .font(.caption.weight(.medium))
                                .foregroundStyle(queued != nil ? Color("VeluneAccent") : .secondary)
                                .lineLimit(1)
                                .padding(.horizontal, 8).padding(.vertical, 2)
                                .background((queued != nil ? Color("VeluneAccent") : Color.secondary).opacity(0.1), in: Capsule())
                        }
                        Text("\(group.members.count)")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.tertiary)
                        Spacer(minLength: 4)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("offline-group-" + group.name)

                Button {
                    Task { await collection.apply(.pin(PinnedNodeGroup(name: group.name, kind: group.type), enabled: !isPinned)) }
                } label: {
                    Image(systemName: isPinned ? "pin.fill" : "pin")
                        .font(.caption)
                        .foregroundStyle(isPinned ? Color("VeluneAccent") : .secondary)
                        .frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!collectionReady)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)

            if isExpanded {
                Divider()
                let filtered = group.members.filter { member in
                    matches(member.name) && (!favoritesOnly || isFavorite(group: group.name, node: member.name, kind: member.type))
                }
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 185, maximum: 245), spacing: 8)], spacing: 8) {
                    ForEach(Array(filtered.enumerated()), id: \.offset) { _, member in
                        let selected = queued?.node == member.name && queued?.nodeType == member.type
                        let fav = isFavorite(group: group.name, node: member.name, kind: member.type)
                        compactNodeCard(
                            name: member.name,
                            protocolType: member.type,
                            supportsUDP: member.supportsUDP,
                            isGroup: member.isGroup,
                            selected: selected,
                            favorite: fav,
                            delay: nil,
                            selectable: group.selectable && preselection.canQueue && !preselection.stale,
                            onSelect: { Task { await preselection.queue(group: group.name, node: member.name) } },
                            onToggleFavorite: collectionReady ? {
                                let item = NodeFavorite(group: group.name, node: member.name, kind: member.type)
                                Task { await collection.apply(.favorite(item, enabled: !fav)) }
                            } : nil,
                            onMeasure: nil
                        )
                    }
                }
                .padding(12)
            }
        }
        .background(.background, in: .rect(cornerRadius: 12, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(.primary.opacity(0.08))
                .allowsHitTesting(false)
        }
    }

    private func compactNodeCard(
        name: String,
        protocolType: String,
        supportsUDP: Bool,
        isGroup: Bool,
        selected: Bool,
        favorite: Bool,
        delay: MacDelayState?,
        selectable: Bool,
        onSelect: @escaping () -> Void,
        onToggleFavorite: (() -> Void)?,
        onMeasure: (() -> Void)?
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top, spacing: 6) {
                Text(name)
                    .font(.callout.weight(selected ? .semibold : .medium))
                    .foregroundStyle(selected ? Color("VeluneAccent") : .primary)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if let onToggleFavorite {
                    Button(action: onToggleFavorite) {
                        Image(systemName: favorite ? "star.fill" : "star")
                            .font(.system(size: 11))
                            .foregroundStyle(favorite ? Color.orange : Color.secondary.opacity(0.55))
                    }
                    .buttonStyle(.plain)
                }
            }
            Spacer(minLength: 0)
            HStack(alignment: .center, spacing: 5) {
                Text(protocolType)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 5).padding(.vertical, 1.5)
                    .background(.primary.opacity(0.06), in: Capsule())
                if supportsUDP {
                    Text("UDP").font(.caption2).foregroundStyle(.tertiary)
                }
                Spacer(minLength: 2)
                if let onMeasure {
                    Button(action: onMeasure) {
                        if let delay {
                            Text(delay.text)
                                .font(.caption2.monospacedDigit().weight(.medium))
                                .foregroundStyle(delay.color)
                        } else {
                            Image(systemName: "bolt.fill")
                                .font(.system(size: 10))
                                .foregroundStyle(.secondary.opacity(0.75))
                        }
                    }
                    .buttonStyle(.plain)
                    .disabled(batchTasks.values.isEmpty == false && delay?.isMeasuring == true)
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, minHeight: 62, alignment: .topLeading)
        .background(selected ? Color("VeluneAccent").opacity(0.09) : Color(nsColor: .controlBackgroundColor),
                    in: .rect(cornerRadius: 10, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(selected ? Color("VeluneAccent") : .primary.opacity(0.08), lineWidth: selected ? 1.5 : 1)
                .allowsHitTesting(false)
        }
        .contentShape(Rectangle())
        .onTapGesture {
            if selectable || isGroup { onSelect() }
        }
    }

    private func initializeDefaultExpansionIfNeeded() {
        guard !hasInitializedExpansion else { return }
        if isLive, let first = liveVisibleGroups.first(where: \.selectable) ?? liveVisibleGroups.first {
            hasInitializedExpansion = true
            expandedGroups = [first.name]
            Task { await loadLiveMembers(for: first.name) }
        } else if !isLive, let first = offlineVisibleGroups.first(where: \.selectable) ?? offlineVisibleGroups.first {
            hasInitializedExpansion = true
            expandedGroups = [first.name]
        }
    }

    private func matches(_ text: String) -> Bool {
        query.isEmpty || text.localizedCaseInsensitiveContains(query)
    }

    private func isFavorite(group: String, node: String, kind: String) -> Bool {
        favorites.contains(NodeFavorite(group: group, node: node, kind: kind))
    }

    private func loadLiveMembers(for groupName: String, startOffset: Int = 0, append: Bool = false) async {
        guard isLive, let session = controller.session else { return }
        loadingGroups.insert(groupName)
        errorsByGroup[groupName] = nil
        defer { loadingGroups.remove(groupName) }
        do {
            var collected = append ? (liveMembersByGroup[groupName] ?? []) : []
            var offset = startOffset
            var next: Int?
            while collected.count < (append ? startOffset + 512 : 512) {
                let page = try await controller.members(of: groupName, query: "", offset: offset)
                guard controller.session == session else { return }
                liveGroupDetails[groupName] = page.group
                collected += page.items
                next = page.nextOffset
                if let nextOffset = next { offset = nextOffset }
                else { break }
            }
            liveMembersByGroup[groupName] = collected
            liveNextOffsetByGroup[groupName] = next
        } catch is CancellationError { return }
        catch { errorsByGroup[groupName] = NodeController.message(error) }
    }

    private func selectLiveMember(group: String, node: String) async {
        do {
            let summary = try await controller.select(group: group, node: node)
            liveGroupDetails[group] = summary
        } catch is CancellationError { return }
        catch { errorsByGroup[group] = NodeController.message(error) }
    }

    private func measureSingle(group: String, node: String) async {
        let session = controller.session
        delaysByGroup[group, default: [:]][node] = .measuring
        do {
            let result = try await controller.measure(group: group, node: node)
            guard controller.session == session else { return }
            delaysByGroup[group, default: [:]][node] = .measured(result.durationMilliseconds)
        } catch is CancellationError { return }
        catch {
            if controller.session == session {
                delaysByGroup[group, default: [:]][node] = .failed("超时")
            }
        }
    }

    private func runBatchDelay(for groupName: String) async {
        guard let session = controller.session else { return }
        if liveMembersByGroup[groupName] == nil {
            await loadLiveMembers(for: groupName)
        }
        defer {
            for (name, value) in delaysByGroup[groupName] ?? [:] where value.isMeasuring {
                delaysByGroup[groupName, default: [:]][name] = .failed("取消")
            }
            batchTasks[groupName] = nil
            batchProgress[groupName] = nil
        }
        let members = liveMembersByGroup[groupName] ?? []
        var seen = Set<String>()
        let names = members.map(\.name).filter { seen.insert($0).inserted && matches($0) }
        guard !names.isEmpty else { return }
        batchProgress[groupName] = (0, names.count)
        var done = 0
        await withTaskGroup(of: (String, MacDelayState).self) { tasks in
            var next = 0
            @MainActor func submit(_ name: String) {
                delaysByGroup[groupName, default: [:]][name] = .measuring
                tasks.addTask { [controller] in
                    do {
                        let result = try await controller.measure(group: groupName, node: name)
                        return (name, .measured(result.durationMilliseconds))
                    } catch {
                        return (name, .failed("超时"))
                    }
                }
            }
            while next < min(4, names.count) { submit(names[next]); next += 1 }
            while let result = await tasks.next() {
                guard !Task.isCancelled, controller.session == session else {
                    tasks.cancelAll()
                    return
                }
                delaysByGroup[groupName, default: [:]][result.0] = result.1
                done += 1
                batchProgress[groupName] = (done, names.count)
                if next < names.count { submit(names[next]); next += 1 }
            }
        }
    }

    private func cancelAllBatchTasks() {
        for task in batchTasks.values { task.cancel() }
        batchTasks.removeAll()
        batchProgress.removeAll()
    }
}

private enum MacDelayState: Sendable {
    case measuring, measured(UInt16), failed(String)
    var milliseconds: UInt16? { if case .measured(let value) = self { value } else { nil } }
    var isMeasuring: Bool { if case .measuring = self { true } else { false } }
    var text: String {
        switch self {
        case .measuring: "…"
        case .measured(let value): "\(value) ms"
        case .failed(let message): message
        }
    }
    var color: Color {
        switch self {
        case .measuring: .secondary
        case .measured(let value): value < 150 ? .green : (value < 400 ? .orange : .red)
        case .failed: .red
        }
    }
}
#endif
