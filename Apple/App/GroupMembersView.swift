import SwiftUI

struct GroupMembersView: View {
    @Bindable var controller: NodeController
    @Bindable var collection: NodeCollectionController
    let initialGroup: ProxyGroupSummary
    var synthetic = false
    var requestedFavorite: NodeFavorite?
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

    private var sortOrder: NodeSortOrder { collection.snapshot?.sortOrders[initialGroup.name] ?? .configuration }
    private var collectionReady: Bool { collection.canEdit && collection.profileID == controller.session?.identity?.profileID }
    private var groupFavorites: [NodeFavorite] {
        guard collection.profileID == controller.session?.identity?.profileID else { return [] }
        return collection.snapshot?.favorites.filter { $0.group == initialGroup.name } ?? []
    }
    private var visibleIndices: [Int] {
        let measured = delays.compactMapValues { $0.milliseconds }
        return NodeDisplayOrder.indices(names: items.map(\.name), delays: measured, order: sortOrder).filter {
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

    var body: some View {
        List {
            if synthetic { Section { Text("合成配置测试，不建立系统隧道。").foregroundStyle(.secondary) } }
            Section {
                LabeledContent("策略", value: group.typeTitle)
                if !group.selected.isEmpty {
                    LabeledContent("当前节点", value: group.selected)
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel("当前节点")
                        .accessibilityValue(group.selected)
                        .accessibilityIdentifier("current-node")
                }
                if !group.selectable {
                    Text("由内核自动选择，无需手动切换。").font(.footnote).foregroundStyle(.secondary)
                }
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
                ForEach(visibleIndices, id: \.self) { index in
                    let member = items[index]
                    memberRow(member)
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
        .searchable(text: $query, prompt: "搜索节点")
        .toolbar {
            Menu("显示方式", systemImage: "line.3.horizontal.decrease") {
                Picker("排序", selection: Binding(get: { sortOrder }, set: { order in
                    Task { await collection.apply(.sort(group: initialGroup.name, order: order)) }
                })) {
                    Text("配置顺序").tag(NodeSortOrder.configuration)
                    Text("名称").tag(NodeSortOrder.name)
                    Text("延迟").tag(NodeSortOrder.latency)
                }.disabled(!collectionReady)
                Toggle("仅看收藏", isOn: $favoritesOnly)
            }.accessibilityIdentifier("node-display-options")
            Button(query.isEmpty ? "测试整组" : "测试搜索结果", systemImage: "speedometer") {
                let id = UUID()
                batchID = id
                batchTask = Task { await runBatch(id: id) }
            }.disabled(batchID != nil || loading || controller.session == nil)
        }
        .task(id: (controller.session?.sessionID?.uuidString ?? "") + query + sortOrder.rawValue + String(favoritesOnly)) { await reload() }
        .onDisappear { batchTask?.cancel() }
    }

    private func memberRow(_ member: ProxyMemberSummary) -> some View {
        HStack(spacing: 12) {
            if group.selectable {
                Button { Task { await select(member) } } label: { memberLabel(member) }
                    .buttonStyle(.plain).disabled(controller.mutating)
                    .accessibilityLabel("选择 \(member.name)")
            } else { memberLabel(member) }
            if member.isGroup {
                NavigationLink {
                    GroupMembersView(controller: controller, collection: collection, initialGroup: ProxyGroupSummary(
                        name: member.name, type: member.type, selected: "", selectable: false, memberCount: 0
                    ), synthetic: synthetic)
                } label: { Image(systemName: "chevron.right") }
                    .accessibilityLabel("打开策略组 \(member.name)")
            }
            Button { Task { await collection.apply(.favorite(bookmark(member), enabled: !isFavorite(member))) } } label: {
                Image(systemName: isFavorite(member) ? "star.fill" : "star")
            }.buttonStyle(.borderless).frame(minWidth: 44, minHeight: 44)
                .accessibilityLabel("\(isFavorite(member) ? "取消收藏" : "收藏") \(member.name)")
                .disabled(!collectionReady)
            Button { Task { await measure(member.name) } } label: { Image(systemName: "speedometer") }
                .buttonStyle(.borderless)
                .frame(minWidth: 44, minHeight: 44)
                .accessibilityLabel("测试 \(member.name) 延迟")
                .disabled(batchID != nil || delays[member.name]?.isMeasuring == true)
        }
    }

    private func memberLabel(_ member: ProxyMemberSummary) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 4) {
                Text(member.name).font(.headline)
                Text(member.type).font(.caption).foregroundStyle(.secondary)
                if let delay = delays[member.name] { Text(delay.text).font(.caption).foregroundStyle(.secondary) }
            }
            Spacer()
            if group.selected == member.name {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.tint).accessibilityLabel("当前节点")
            }
        }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle()).padding(.vertical, 4)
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
            let needsAll = sortOrder != .configuration || favoritesOnly || requestedFavorite != nil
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
        } catch is CancellationError { return }
        catch { failure = NodeController.message(error) }
    }

    private func measure(_ name: String) async {
        let session = controller.session, id = loadID
        delays[name] = .measuring
        do {
            let result = try await controller.measure(group: initialGroup.name, node: name)
            guard controller.session == session, id == loadID else { return }
            delays[name] = .measured(result.durationMilliseconds)
        } catch is CancellationError { return }
        catch { if id == loadID, controller.session == session { delays[name] = .failed(NodeController.message(error)) } }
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
                while next < min(4, names.count) { submit(names[next]); next += 1 }
                while let result = await tasks.next() {
                    guard !Task.isCancelled, controller.session == session, viewID == loadID else { tasks.cancelAll(); return }
                    delays[result.name] = result.value; testedCount += 1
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
