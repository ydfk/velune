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
    @State private var activeOfflineGroup: CatalogGroup?
    @State private var activeOfflinePrepared: PreparedProfile?
    @State private var activeOfflineQuery = ""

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
            offlineSection
            runtimeGroupsSection
            if controller.loading { ProgressView("正在读取代理资料") }
            if let failure = controller.failure { Section { Text(failure).foregroundStyle(.secondary) } }
        }
        .veluneTopBarTitle("代理")
        .searchable(text: $query, prompt: "搜索策略组")
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                toolbarModeMenu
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
                    .accessibilityLabel(testingNames.isEmpty ? "测速全部策略组" : "取消测速")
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
        // 非全局模式隐藏内建 GLOBAL 组并严格保留配置文件原始顺序。
        controller.groups.filter { group in
            !group.hidden && (controller.mode == .global || group.name != "GLOBAL")
        }
    }

    @ViewBuilder private var toolbarModeMenu: some View {
        if controller.session != nil {
            Menu {
                ForEach(ProxyMode.allCases, id: \.self) { mode in
                    Button {
                        Task { await controller.setMode(mode) }
                    } label: {
                        if controller.mode == mode {
                            Label(mode.title, systemImage: "checkmark")
                        } else {
                            Text(mode.title)
                        }
                    }
                }
            } label: {
                Label(controller.mode?.title ?? "模式", systemImage: modeSymbol(controller.mode))
            }
            .disabled(controller.mutating || controller.loading)
            .accessibilityIdentifier("proxy-mode")
            .accessibilityLabel("分流模式")
        } else if let prepared = offline.prepared,
                  preselection.profileID == prepared.snapshot.profileID,
                  !preselection.stale {
            let currentMode = preselection.pending?.mode
                ?? preselection.preferences?.mode
                ?? ProxyMode(rawValue: prepared.catalog?.mode ?? "")
                ?? .rule
            Menu {
                ForEach(ProxyMode.allCases, id: \.self) { mode in
                    Button {
                        Task { await preselection.queueMode(mode) }
                    } label: {
                        if currentMode == mode {
                            Label(mode.title, systemImage: "checkmark")
                        } else {
                            Text(mode.title)
                        }
                    }
                }
            } label: {
                Label(currentMode.title, systemImage: modeSymbol(currentMode))
            }
            .disabled(!preselection.canQueue || model.isBusy)
            .accessibilityIdentifier("proxy-mode")
            .accessibilityLabel("分流模式")
        }
    }

    private func modeSymbol(_ mode: ProxyMode?) -> String {
        switch mode {
        case .rule: "arrow.triangle.branch"
        case .global: "globe"
        case .direct: "arrow.right"
        case nil: "slider.horizontal.3"
        }
    }

    @ViewBuilder private var connectionSection: some View {
        if controller.session == nil {
            if profileID == nil {
                ContentUnavailableView {
                    Label("先选择一份配置", systemImage: "network")
                } description: { Text("导入后即可浏览策略组并选择代理节点。") } actions: {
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

    @ViewBuilder private var runtimeGroupsSection: some View {
        if controller.session != nil {
            Section {
                ForEach(visibleGroups) { group in
                    groupRowButton(group).contextMenu {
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
            } header: {
                Text("策略组")
            } footer: {
                if controller.mode == .direct && !synthetic {
                    Text("直连模式仍保持系统隧道连接。")
                }
            }
        }
    }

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
                iconURL: group.icon,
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

    /// 按当前选中链路向下解析已知延迟，避免切换子组后父组延迟失真。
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
        for group in controller.groups where group.selected == groupName {
            if let updated = nodeDelays[groupName] {
                nodeDelays[group.name] = updated
            } else {
                nodeDelays.removeValue(forKey: group.name)
            }
        }
        model.publishWidgetSnapshot()
    }

    nonisolated private static func failureBadge(for error: any Error) -> GroupDelayBadge {
        if case CoreControlFailure.timeout = error { return .failed("超时") }
        return .failed("失败")
    }

    private func testSingleGroup(_ group: ProxyGroupSummary) async {
        guard let session = controller.session, !group.selected.isEmpty else { return }
        testingNames.insert(group.name)
        nodeDelays[group.name] = .measuring
        defer { testingNames.remove(group.name) }
        do {
            let result = try await controller.measure(group: group.name, node: group.selected)
            guard ProviderReport.sameSession(controller.session, session) else { return }
            let badge = GroupDelayBadge.measured(result.durationMilliseconds)
            nodeDelays[group.name] = badge
            nodeDelays[group.selected] = badge
        } catch is CancellationError {
            nodeDelays.removeValue(forKey: group.name)
        } catch {
            guard ProviderReport.sameSession(controller.session, session) else { return }
            nodeDelays[group.name] = Self.failureBadge(for: error)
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
                        return (group.name, group.selected, Self.failureBadge(for: error))
                    }
                }
            }
            while next < min(3, targets.count) { submit(targets[next]); next += 1 }
            while let result = await tasks.next() {
                guard !Task.isCancelled, ProviderReport.sameSession(controller.session, session) else { tasks.cancelAll(); return }
                testingNames.remove(result.0)
                nodeDelays[result.0] = result.2
                if case .measured = result.2 {
                    nodeDelays[result.1] = result.2
                }
                if next < targets.count { submit(targets[next]); next += 1 }
            }
        }
    }
}

enum StrategyFilter: String, CaseIterable {
    case all = "全部", manual = "手动", automatic = "自动"
    func matches(_ selectable: Bool) -> Bool { self == .all || (self == .manual) == selectable }
}

enum GroupDelayBadge: Sendable, Equatable {
    case measuring, measured(UInt16), failed(String)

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
        case .failed(let label): label
        }
    }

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
    let name: String
    let manual: Bool
    let detail: String
    let count: Int
    let kind: String
    var iconURL: String?
    var delayText: String?
    var delayColor: Color = .secondary
    var isMeasuring = false
    var showsChevron = false
    var onTapDelay: (() -> Void)?

    var body: some View {
        let parts = EmojiNameParts.split(name)
        let detailParts = EmojiNameParts.split(detail)
        HStack(alignment: .center, spacing: 10) {
            ProxyBadgeIcon(
                emoji: parts.emoji,
                iconURL: iconURL,
                fallbackSymbol: manual ? "arrow.right.circle.fill" : "arrow.triangle.2.circlepath.circle.fill",
                size: 19
            )

            VStack(alignment: .leading, spacing: 2) {
                Text(parts.title)
                    .font(.subheadline.weight(.medium))
                    .lineLimit(1)
                HStack(alignment: .center, spacing: 4) {
                    Text(kind)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    if isMeasuring {
                        ProgressView().controlSize(.mini)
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
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            HStack(spacing: 4) {
                if !detail.isEmpty {
                    HStack(spacing: 3) {
                        if let emoji = detailParts.emoji {
                            Text(emoji).font(.system(size: 12))
                        }
                        Text(detailParts.title)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }
                if showsChevron {
                    Image(systemName: "chevron.right")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.tertiary)
                        .accessibilityHidden(true)
                }
            }
            .frame(maxWidth: 160, alignment: .trailing)
        }
        .padding(.vertical, 2)
        .contentShape(Rectangle())
        .listRowInsets(EdgeInsets(top: 5, leading: 14, bottom: 5, trailing: 12))
    }
}
