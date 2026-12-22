import SwiftUI

/// 对齐 Clash Mi showNodeSelect：底部大高度弹窗展示带序号高密度节点列表，选中可选节点后立即收起。
struct ProxyGroupSheetView: View {
    @Bindable var controller: NodeController
    @Bindable var collection: NodeCollectionController
    let initialGroup: ProxyGroupSummary
    var synthetic = false
    var requestedFavorite: NodeFavorite?
    @Binding var delaySortEnabled: Bool
    @Binding var sharedDelays: [String: GroupDelayBadge]
    var onSelected: ((String, String) -> Void)?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            GroupMembersContentView(
                controller: controller,
                collection: collection,
                initialGroup: initialGroup,
                synthetic: synthetic,
                requestedFavorite: requestedFavorite,
                isSheet: true,
                delaySortOverride: $delaySortEnabled,
                sharedDelays: $sharedDelays,
                onSelectCompleted: { groupName, nodeName in
                    onSelected?(groupName, nodeName)
                    dismiss()
                },
                onCloseSheet: { dismiss() }
            )
        }
    }
}

/// 供概览页 RoutePanel 推入导航使用的策略组成员页（与 Sheet 共用同一高密度核心视图）。
struct GroupMembersView: View {
    @Bindable var controller: NodeController
    @Bindable var collection: NodeCollectionController
    let initialGroup: ProxyGroupSummary
    var synthetic = false
    var requestedFavorite: NodeFavorite?
    @State private var localDelaySort = false
    @State private var localDelays: [String: GroupDelayBadge] = [:]

    var body: some View {
        GroupMembersContentView(
            controller: controller,
            collection: collection,
            initialGroup: initialGroup,
            synthetic: synthetic,
            requestedFavorite: requestedFavorite,
            isSheet: false,
            delaySortOverride: $localDelaySort,
            sharedDelays: $localDelays
        )
    }
}

private struct GroupMembersContentView: View {
    @Bindable var controller: NodeController
    @Bindable var collection: NodeCollectionController
    let initialGroup: ProxyGroupSummary
    var synthetic = false
    var requestedFavorite: NodeFavorite?
    let isSheet: Bool
    @Binding var delaySortOverride: Bool
    @Binding var sharedDelays: [String: GroupDelayBadge]
    var onSelectCompleted: ((String, String) -> Void)?
    var onCloseSheet: (() -> Void)?

    @State private var page: ProxyMemberPage?
    @State private var items: [ProxyMemberSummary] = []
    @State private var selected: ProxyGroupSummary?
    @State private var query = ""
    @State private var favoritesOnly = false
    @State private var completedAll = false
    @State private var measurementSession: UUID?
    @State private var loading = false
    @State private var failure: String?
    @State private var loadID = UUID()
    @State private var delays: [String: DelayDisplay] = [:]
    @State private var batchTask: Task<Void, Never>?
    @State private var batchID: UUID?
    @State private var testedCount = 0
    @State private var totalCount = 0

    private var group: ProxyGroupSummary { selected ?? page?.group ?? initialGroup }

    private var storedSortOrder: NodeSortOrder { collection.snapshot?.sortOrders[initialGroup.name] ?? .configuration }
    private var effectiveSortOrder: NodeSortOrder { delaySortOverride ? .latency : storedSortOrder }
    private var collectionReady: Bool { collection.canEdit && collection.profileID == controller.session?.identity?.profileID }
    private var groupFavorites: [NodeFavorite] {
        guard collection.profileID == controller.session?.identity?.profileID else { return [] }
        return collection.snapshot?.favorites.filter { $0.group == initialGroup.name } ?? []
    }
    private var visibleIndices: [Int] {
        var measured: [String: UInt16] = [:]
        for item in items {
            if let value = delays[item.name]?.milliseconds ?? sharedDelays[item.name]?.milliseconds {
                measured[item.name] = value
            }
        }
        return NodeDisplayOrder.indices(names: items.map(\.name), delays: measured, order: effectiveSortOrder).filter {
            !favoritesOnly || isFavorite(items[$0])
        }
    }
    private var missingFavorites: [NodeFavorite] {
        guard completedAll, query.isEmpty else { return [] }
        return groupFavorites.filter { favorite in !items.contains { $0.name == favorite.node && $0.type == favorite.kind } }
    }
    private func bookmark(_ member: ProxyMemberSummary) -> NodeFavorite {
        NodeFavorite(group: initialGroup.name, node: member.name, kind: member.type)
    }
    private func isFavorite(_ member: ProxyMemberSummary) -> Bool { groupFavorites.contains(bookmark(member)) }

    private func displayDelay(for name: String) -> DelayDisplay? {
        if let local = delays[name] { return local }
        guard let shared = sharedDelays[name] else { return nil }
        switch shared {
        case .measuring: return .measuring
        case .measured(let ms): return .measured(ms)
        case .failed: return .failed("超时")
        }
    }

    var body: some View {
        List {
            if synthetic { Section { Text("合成配置测试，不建立系统隧道。").foregroundStyle(.secondary) } }
            Section {
                HStack(alignment: .center, spacing: 8) {
                    Text(group.typeTitle)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                    if !group.selected.isEmpty {
                        Text("·")
                            .foregroundStyle(.tertiary)
                        Text(group.selected)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(Color("VeluneAccent"))
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .accessibilityElement(children: .ignore)
                            .accessibilityLabel("当前节点")
                            .accessibilityValue(group.selected)
                            .accessibilityIdentifier("current-node")
                    }
                    Spacer(minLength: 4)
                    if !group.selectable {
                        Text("自动选择")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
                .listRowInsets(EdgeInsets(top: 6, leading: 14, bottom: 6, trailing: 14))
            }
            if let notice = controller.persistenceNotice { Section { Text(notice).foregroundStyle(.secondary) } }
            if batchID != nil {
                Section {
                    ProgressView(value: Double(testedCount), total: Double(max(totalCount, 1)))
                    Text("已测试 \(testedCount)/\(totalCount)").font(.footnote).foregroundStyle(.secondary)
                    Button("取消测试") { batchTask?.cancel() }
                }
            }
            Section("节点") {
                ForEach(Array(visibleIndices.enumerated()), id: \.element) { position, index in
                    let member = items[index]
                    memberRow(member, rowNumber: position + 1)
                }
                if page?.nextOffset != nil {
                    Button("载入更多节点") { Task { await loadMore() } }.disabled(loading || batchID != nil)
                }
            }
            if favoritesOnly && visibleIndices.isEmpty && !loading {
                Text("这份策略组中还没有可用的收藏。").foregroundStyle(.secondary)
            }
            if !missingFavorites.isEmpty {
                Section("当前不可用的收藏") {
                    ForEach(missingFavorites) { favorite in
                        VStack(alignment: .leading, spacing: 8) {
                            Text(favorite.node).font(.headline)
                            Text("配置中已找不到对应名称与类型。").font(.footnote).foregroundStyle(.secondary)
                            Button("取消收藏") { Task { await collection.apply(.favorite(favorite, enabled: false)) } }
                                .disabled(!collectionReady)
                        }.padding(.vertical, 4)
                    }
                }
            }
            if loading { ProgressView("正在读取节点") }
            if let failure = collection.failure { Section { Text(failure).foregroundStyle(.secondary) } }
            if let failure { Section { Text(failure).foregroundStyle(.secondary) } }
        }
        .navigationTitle(initialGroup.name)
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
            ToolbarItemGroup(placement: .primaryAction) {
                Button {
                    delaySortOverride.toggle()
                    // 关闭延迟排序时同步将本组持久化排序恢复为配置默认顺序，避免排序状态不一致。
                    if !delaySortOverride && storedSortOrder != .configuration && collectionReady {
                        Task { await collection.apply(.sort(group: initialGroup.name, order: .configuration)) }
                    }
                } label: {
                    Image(systemName: "arrow.up.arrow.down")
                        .foregroundStyle(delaySortOverride ? Color.green : Color.primary)
                }
                .accessibilityLabel(delaySortOverride ? "关闭按延迟排序" : "开启按延迟排序")

                Menu("显示方式", systemImage: "line.3.horizontal.decrease") {
                    Picker("排序", selection: Binding(get: { storedSortOrder }, set: { order in
                        delaySortOverride = (order == .latency)
                        Task { await collection.apply(.sort(group: initialGroup.name, order: order)) }
                    })) {
                        Text("配置顺序").tag(NodeSortOrder.configuration)
                        Text("名称").tag(NodeSortOrder.name)
                        Text("延迟").tag(NodeSortOrder.latency)
                    }.disabled(!collectionReady)
                    Toggle("仅看收藏", isOn: $favoritesOnly)
                }.accessibilityIdentifier("node-display-options")

                Button {
                    if batchID != nil {
                        batchTask?.cancel()
                    } else {
                        let id = UUID()
                        batchID = id
                        batchTask = Task { await runBatch(id: id) }
                    }
                } label: {
                    if batchID != nil {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: "bolt.fill")
                    }
                }
                .accessibilityLabel(batchID != nil ? "取消测试" : (query.isEmpty ? "测试整组" : "测试搜索结果"))
                .disabled(loading || controller.session == nil)
            }
        }
        .task(id: (controller.session?.sessionID?.uuidString ?? "") + query + effectiveSortOrder.rawValue + String(favoritesOnly)) {
            await reload()
        }
        .onDisappear { batchTask?.cancel() }
    }

    private func memberRow(_ member: ProxyMemberSummary, rowNumber: Int) -> some View {
        let isCurrent = group.selected == member.name
        return HStack(alignment: .center, spacing: 4) {
            if group.selectable {
                Button { Task { await select(member) } } label: { memberLabel(member, rowNumber: rowNumber, isCurrent: isCurrent) }
                    .buttonStyle(.plain)
                    .disabled(controller.mutating)
                    .accessibilityLabel("选择 \(member.name)")
            } else {
                memberLabel(member, rowNumber: rowNumber, isCurrent: isCurrent)
            }
            if member.isGroup {
                NavigationLink {
                    GroupMembersContentView(
                        controller: controller,
                        collection: collection,
                        initialGroup: ProxyGroupSummary(
                            name: member.name, type: member.type, selected: "", selectable: false, memberCount: 0
                        ),
                        synthetic: synthetic,
                        isSheet: false,
                        delaySortOverride: $delaySortOverride,
                        sharedDelays: $sharedDelays
                    )
                } label: {
                    Image(systemName: "chevron.right")
                        .font(.caption2.bold())
                        .foregroundStyle(.tertiary)
                        .frame(width: 22, height: 28)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("打开策略组 \(member.name)")
            }
            Button { Task { await collection.apply(.favorite(bookmark(member), enabled: !isFavorite(member))) } } label: {
                Image(systemName: isFavorite(member) ? "star.fill" : "star")
                    .font(.system(size: 13))
                    .foregroundStyle(isFavorite(member) ? Color.orange : Color.secondary.opacity(0.55))
                    .frame(width: 28, height: 28)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("\(isFavorite(member) ? "取消收藏" : "收藏") \(member.name)")
            .disabled(!collectionReady)
        }
        .contextMenu {
            Button("测试延迟", systemImage: "bolt.fill") {
                Task { await measure(member.name) }
            }
            .disabled(batchID != nil || delays[member.name]?.isMeasuring == true)
            Button(isFavorite(member) ? "取消收藏" : "收藏节点", systemImage: isFavorite(member) ? "star.slash" : "star") {
                Task { await collection.apply(.favorite(bookmark(member), enabled: !isFavorite(member))) }
            }
            .disabled(!collectionReady)
        }
        .listRowBackground(isCurrent ? Color("VeluneAccent").opacity(0.11) : nil)
        .listRowInsets(EdgeInsets(top: 4, leading: 12, bottom: 4, trailing: 10))
    }

    private func memberLabel(_ member: ProxyMemberSummary, rowNumber: Int, isCurrent: Bool) -> some View {
        let delay = displayDelay(for: member.name)
        return HStack(alignment: .center, spacing: 8) {
            Text("\(rowNumber)")
                .font(.caption2.monospacedDigit())
                .foregroundStyle(isCurrent ? Color("VeluneAccent") : .secondary)
                .frame(minWidth: 22, alignment: .trailing)

            VStack(alignment: .leading, spacing: 1) {
                Text(member.name)
                    .font(.subheadline.weight(isCurrent ? .semibold : .regular))
                    .foregroundStyle(isCurrent ? Color("VeluneAccent") : .primary)
                    .lineLimit(1)
                HStack(spacing: 5) {
                    Text(member.type)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    if let delay {
                        if delay.isMeasuring {
                            ProgressView().controlSize(.mini)
                        } else {
                            Button {
                                Task { await measure(member.name) }
                            } label: {
                                Text("(\(delay.text))")
                                    .font(.caption2.monospacedDigit().weight(.medium))
                                    .foregroundStyle(delay.color)
                                    .lineLimit(1)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("测试 \(member.name) 延迟")
                            .disabled(batchID != nil)
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if isCurrent {
                Image(systemName: "checkmark.circle.fill")
                    .font(.callout)
                    .foregroundStyle(Color("VeluneAccent"))
                    .accessibilityLabel("当前节点")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .padding(.vertical, 1)
    }

    private func reload() async {
        batchTask?.cancel()
        let id = UUID(), session = controller.session
        loadID = id
        loading = true; failure = nil; selected = nil; items = []; page = nil; completedAll = false
        if measurementSession != session?.sessionID { delays = [:]; measurementSession = session?.sessionID }
        else {
            for (name, result) in delays where result.isMeasuring { delays[name] = .failed("已取消") }
        }
        defer { if id == loadID { loading = false } }
        do {
            try await Task.sleep(for: .milliseconds(250))
            var loaded: [ProxyMemberSummary] = [], offset = 0
            // 默认自动连续拉取全部成员（上限 4096），避免每次仅展示 16 个节点需手动翻页。
            let needsAll = true
            while true {
                try Task.checkCancellation()
                let result = try await controller.members(of: initialGroup.name, query: query, offset: offset)
                guard id == loadID, controller.session == session else { return }
                if needsAll && result.total > 4096 { throw CoreControlFailure.tooLarge }
                loaded += result.items
                if needsAll, let next = result.nextOffset { offset = next; continue }
                page = result; items = loaded; completedAll = result.nextOffset == nil
                break
            }
        } catch is CancellationError { return }
        catch { if id == loadID { failure = NodeController.message(error) } }
    }

    private func loadMore() async {
        guard !loading, let offset = page?.nextOffset else { return }
        let id = loadID, session = controller.session
        loading = true
        defer { if id == loadID { loading = false } }
        do {
            let result = try await controller.members(of: initialGroup.name, query: query, offset: offset)
            guard id == loadID, controller.session == session else { return }
            page = result; items += result.items; completedAll = result.nextOffset == nil
        } catch { if id == loadID { failure = NodeController.message(error) } }
    }

    private func select(_ member: ProxyMemberSummary) async {
        let session = controller.session
        do {
            let result = try await controller.select(group: initialGroup.name, node: member.name)
            guard controller.session == session else { return }
            selected = result
            onSelectCompleted?(initialGroup.name, member.name)
        } catch is CancellationError { return }
        catch { failure = NodeController.message(error) }
    }

    private func measure(_ name: String) async {
        let session = controller.session, id = loadID
        delays[name] = .measuring
        sharedDelays[name] = .measuring
        do {
            let result = try await controller.measure(group: initialGroup.name, node: name)
            guard controller.session == session, id == loadID else { return }
            delays[name] = .measured(result.durationMilliseconds)
            sharedDelays[name] = .measured(result.durationMilliseconds)
            if group.selected == name {
                sharedDelays[initialGroup.name] = .measured(result.durationMilliseconds)
            }
        } catch is CancellationError {
            sharedDelays.removeValue(forKey: name)
            return
        } catch {
            if id == loadID, controller.session == session {
                delays[name] = .failed(NodeController.message(error))
                sharedDelays[name] = .failed
            }
        }
    }

    private func runBatch(id: UUID) async {
        let session = controller.session, viewID = loadID, groupName = initialGroup.name, search = query
        defer {
            if batchID == id {
                for (name, result) in delays where result.isMeasuring { delays[name] = .failed("已取消") }
                batchID = nil; batchTask = nil
            }
        }
        do {
            var targets: [ProxyMemberSummary] = []
            var offset = 0
            while true {
                try Task.checkCancellation()
                let result = try await controller.members(of: groupName, query: search, offset: offset)
                guard result.total <= 4096 else { throw CoreControlFailure.tooLarge }
                targets += result.items
                guard let next = result.nextOffset else { break }
                offset = next
            }
            guard controller.session == session, viewID == loadID else { return }
            var seen = Set<String>()
            let names = targets.map(\.name).filter { seen.insert($0).inserted }
            totalCount = names.count; testedCount = 0
            await withTaskGroup(of: MeasuredNode.self) { tasks in
                var next = 0
                @MainActor func submit(_ name: String) {
                    delays[name] = .measuring
                    tasks.addTask { [controller] in
                        do {
                            let result = try await controller.measure(group: groupName, node: name)
                            return MeasuredNode(name: name, value: .measured(result.durationMilliseconds))
                        } catch {
                            return MeasuredNode(name: name, value: .failed(NodeController.message(error)))
                        }
                    }
                }
                while next < min(5, names.count) { submit(names[next]); next += 1 }
                while let result = await tasks.next() {
                    guard !Task.isCancelled, controller.session == session, viewID == loadID else { tasks.cancelAll(); return }
                    delays[result.name] = result.value
                    switch result.value {
                    case .measured(let ms):
                        sharedDelays[result.name] = .measured(ms)
                        if group.selected == result.name {
                            sharedDelays[groupName] = .measured(ms)
                        }
                    case .failed:
                        sharedDelays[result.name] = .failed
                    case .measuring:
                        break
                    }
                    testedCount += 1
                    if next < names.count { submit(names[next]); next += 1 }
                }
            }
        } catch is CancellationError { return }
        catch { if viewID == loadID { failure = NodeController.message(error) } }
    }
}

private enum DelayDisplay: Sendable {
    case measuring, measured(UInt16), failed(String)
    var milliseconds: UInt16? { if case .measured(let value) = self { value } else { nil } }
    var isMeasuring: Bool { if case .measuring = self { true } else { false } }
    var text: String {
        switch self {
        case .measuring: "测试中"
        case .measured(let value): "\(value) ms"
        case .failed(let message): message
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

private struct MeasuredNode: Sendable {
    let name: String
    let value: DelayDisplay
}

extension ProxyMode {
    var title: String { switch self { case .rule: "规则"; case .global: "全局"; case .direct: "直连" } }
}

extension ProxyGroupSummary {
    var typeTitle: String {
        switch type {
        case "Selector": "手动选择"
        case "URLTest": "自动测速"
        case "Fallback": "故障切换"
        case "LoadBalance": "负载均衡"
        default: type
        }
    }
}
