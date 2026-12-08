import SwiftUI

struct NodeListView: View {
    @Bindable var controller: NodeController
    var synthetic = false
    @State private var query = ""

    var body: some View {
        Group {
            if controller.session == nil {
                ContentUnavailableView("连接后管理节点", systemImage: "network",
                                       description: Text("连接隧道后，可查看运行中的策略组、切换节点和测试延迟。"))
            } else {
                List {
                    if synthetic { Section { Text("合成配置测试，不建立系统隧道。").foregroundStyle(.secondary) } }
                    if let notice = controller.restorationNotice { Section { Text(notice).foregroundStyle(.secondary) } }
                    if let notice = controller.persistenceNotice { Section { Text(notice).foregroundStyle(.secondary) } }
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
                    Section("策略组") {
                        ForEach(controller.groups.filter { !$0.hidden }) { group in
                            NavigationLink { GroupMembersView(controller: controller, initialGroup: group, synthetic: synthetic) } label: {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(group.name).font(.headline)
                                    Text(group.selected.isEmpty ? group.typeTitle : "\(group.typeTitle) · \(group.selected)")
                                        .font(.subheadline).foregroundStyle(.secondary)
                                }.padding(.vertical, 4)
                            }
                        }
                        if controller.nextGroupsOffset != nil {
                            Button("载入更多策略组") { Task { await controller.loadMoreGroups() } }
                                .disabled(controller.loading)
                        }
                    }
                    if controller.loading { ProgressView("正在读取内核状态") }
                    if let failure = controller.failure { Section { Text(failure).foregroundStyle(.secondary) } }
                }.refreshable { await controller.reload(query: query) }
            }
        }
        .navigationTitle("节点")
        .searchable(text: $query, prompt: "搜索策略组")
        .task(id: (controller.session?.sessionID?.uuidString ?? "") + query) {
            guard controller.session != nil else { return }
            do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
            await controller.reload(query: query)
        }
    }
}

private struct GroupMembersView: View {
    @Bindable var controller: NodeController
    let initialGroup: ProxyGroupSummary
    var synthetic = false
    @State private var page: ProxyMemberPage?
    @State private var items: [ProxyMemberSummary] = []
    @State private var selected: ProxyGroupSummary?
    @State private var query = ""
    @State private var loading = false
    @State private var failure: String?
    @State private var loadID = UUID()
    @State private var delays: [String: DelayDisplay] = [:]
    @State private var batchTask: Task<Void, Never>?
    @State private var batchID: UUID?
    @State private var testedCount = 0
    @State private var totalCount = 0

    private var group: ProxyGroupSummary { selected ?? page?.group ?? initialGroup }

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
                ForEach(Array(items.enumerated()), id: \.offset) { _, member in
                    HStack(spacing: 12) {
                        if group.selectable {
                            Button { Task { await select(member) } } label: { memberLabel(member) }
                                .buttonStyle(.plain).disabled(controller.mutating)
                                .accessibilityLabel("选择 \(member.name)")
                        } else { memberLabel(member) }
                        if member.isGroup {
                            NavigationLink {
                                GroupMembersView(controller: controller, initialGroup: ProxyGroupSummary(
                                    name: member.name, type: member.type, selected: "", selectable: false, memberCount: 0
                                ), synthetic: synthetic)
                            } label: { Image(systemName: "chevron.right") }
                                .accessibilityLabel("打开策略组 \(member.name)")
                        }
                        Button { Task { await measure(member.name) } } label: { Image(systemName: "speedometer") }
                            .buttonStyle(.borderless)
                            .frame(minWidth: 44, minHeight: 44)
                            .accessibilityLabel("测试 \(member.name) 延迟")
                            .disabled(batchID != nil || delays[member.name]?.isMeasuring == true)
                    }
                }
                if page?.nextOffset != nil {
                    Button("载入更多节点") { Task { await loadMore() } }.disabled(loading || batchID != nil)
                }
            }
            if loading { ProgressView("正在读取节点") }
            if let failure { Section { Text(failure).foregroundStyle(.secondary) } }
        }
        .navigationTitle(initialGroup.name)
        .searchable(text: $query, prompt: "搜索节点")
        .toolbar {
            Button(query.isEmpty ? "测试整组" : "测试搜索结果", systemImage: "speedometer") {
                let id = UUID()
                batchID = id
                batchTask = Task { await runBatch(id: id) }
            }.disabled(batchID != nil || loading || controller.session == nil)
        }
        .task(id: (controller.session?.sessionID?.uuidString ?? "") + query) { await reload() }
        .onDisappear { batchTask?.cancel() }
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
        loading = true; failure = nil; selected = nil; items = []; page = nil; delays = [:]
        defer { if id == loadID { loading = false } }
        do {
            try await Task.sleep(for: .milliseconds(250))
            let result = try await controller.members(of: initialGroup.name, query: query)
            guard id == loadID, controller.session == session else { return }
            page = result; items = result.items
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
            page = result; items += result.items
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

private extension ProxyMode {
    var title: String { switch self { case .rule: "规则"; case .global: "全局"; case .direct: "直连" } }
}

private extension ProxyGroupSummary {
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
