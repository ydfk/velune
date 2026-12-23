import SwiftUI

/// 策略组节点选择弹窗：手动组点击直接切换并关闭（子策略组不再深入），自动组只读展示并支持测速。
struct ProxyGroupSheetView: View {
    @Bindable var controller: NodeController
    @Bindable var collection: NodeCollectionController
    let initialGroup: ProxyGroupSummary
    var synthetic = false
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

/// 供概览页 RoutePanel 推入导航使用的策略组成员页。
struct GroupMembersView: View {
    @Bindable var controller: NodeController
    @Bindable var collection: NodeCollectionController
    let initialGroup: ProxyGroupSummary
    var synthetic = false
    @State private var localDelaySort = false
    @State private var localDelays: [String: GroupDelayBadge] = [:]

    var body: some View {
        GroupMembersContentView(
            controller: controller,
            collection: collection,
            initialGroup: initialGroup,
            synthetic: synthetic,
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
    let isSheet: Bool
    @Binding var delaySortOverride: Bool
    @Binding var sharedDelays: [String: GroupDelayBadge]
    var onSelectCompleted: ((String, String) -> Void)?
    var onCloseSheet: (() -> Void)?

    @State private var page: ProxyMemberPage?
    @State private var items: [ProxyMemberSummary] = []
    @State private var selected: ProxyGroupSummary?
    @State private var query = ""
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
    private var effectiveSortOrder: NodeSortOrder { delaySortOverride ? .latency : .configuration }

    private var visibleIndices: [Int] {
        var measured: [String: UInt16] = [:]
        for item in items {
            if let value = delays[item.name]?.milliseconds ?? sharedDelays[item.name]?.milliseconds {
                measured[item.name] = value
            }
        }
        return NodeDisplayOrder.indices(names: items.map(\.name), delays: measured, order: effectiveSortOrder)
    }

    private func displayDelay(for name: String) -> DelayDisplay? {
        if let local = delays[name] { return local }
        guard let shared = sharedDelays[name] else { return nil }
        switch shared {
        case .measuring: return .measuring
        case .measured(let ms): return .measured(ms)
        case .failed(let label): return .failed(label)
        }
    }

    nonisolated private static func failureLabel(for error: any Error) -> String {
        if case CoreControlFailure.timeout = error { return "超时" }
        return "失败"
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
                        Text("·").foregroundStyle(.tertiary)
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
            Section(group.selectable ? "选择节点" : "节点列表") {
                ForEach(Array(visibleIndices.enumerated()), id: \.element) { position, index in
                    memberRow(items[index], rowNumber: position + 1)
                }
                if page?.nextOffset != nil {
                    Button("载入更多节点") { Task { await loadMore() } }.disabled(loading || batchID != nil)
                }
            }
            if loading { ProgressView("正在读取节点") }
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
                    Button { onCloseSheet() } label: { Image(systemName: "xmark") }
                        .accessibilityLabel("关闭")
                }
            }
            ToolbarItemGroup(placement: .primaryAction) {
                Button {
                    delaySortOverride.toggle()
                } label: {
                    Image(systemName: "arrow.up.arrow.down")
                        .foregroundStyle(delaySortOverride ? Color.green : Color.primary)
                }
                .accessibilityLabel(delaySortOverride ? "关闭按延迟排序" : "开启按延迟排序")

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
        .task(id: (controller.session?.sessionID?.uuidString ?? "") + query + effectiveSortOrder.rawValue) {
            await reload()
        }
        .onDisappear { batchTask?.cancel() }
    }

    private func memberRow(_ member: ProxyMemberSummary, rowNumber: Int) -> some View {
        let isCurrent = group.selected == member.name
        return Group {
            if group.selectable {
                // 手动策略组内点击任何成员（包含子策略组）直接切换选择并收起，不再深入子层。
                Button { Task { await select(member) } } label: {
                    memberLabel(member, rowNumber: rowNumber, isCurrent: isCurrent)
                }
                .buttonStyle(.plain)
                .disabled(controller.mutating)
                .accessibilityLabel("选择 \(member.name)")
            } else {
                memberLabel(member, rowNumber: rowNumber, isCurrent: isCurrent)
            }
        }
        .contextMenu {
            Button("测试延迟", systemImage: "bolt.fill") {
                Task { await measure(member.name) }
            }
            .disabled(batchID != nil || delays[member.name]?.isMeasuring == true)
        }
        .listRowBackground(isCurrent ? Color("VeluneAccent").opacity(0.11) : nil)
        .listRowInsets(EdgeInsets(top: 4, leading: 12, bottom: 4, trailing: 12))
    }

    private func memberLabel(_ member: ProxyMemberSummary, rowNumber: Int, isCurrent: Bool) -> some View {
        let delay = displayDelay(for: member.name)
        let parts = EmojiNameParts.split(member.name)
        return HStack(alignment: .center, spacing: 8) {
            Text("\(rowNumber)")
                .font(.caption2.monospacedDigit())
                .foregroundStyle(isCurrent ? Color("VeluneAccent") : .secondary)
                .frame(minWidth: 22, alignment: .trailing)

            if let emoji = parts.emoji {
                Text(emoji).font(.system(size: 16))
            }

            VStack(alignment: .leading, spacing: 1) {
                Text(parts.title)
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
        .padding(.vertical, 2)
    }

    private func reload() async {
        batchTask?.cancel()
        let id = UUID(), session = controller.session
        loadID = id
        loading = true; failure = nil; selected = nil; items = []; page = nil
        if measurementSession != session?.sessionID { delays = [:]; measurementSession = session?.sessionID }
        else {
            for (name, result) in delays where result.isMeasuring { delays[name] = .failed("已取消") }
        }
        defer { if id == loadID { loading = false } }
        do {
            try await Task.sleep(for: .milliseconds(250))
            var loaded: [ProxyMemberSummary] = [], offset = 0
            while true {
                try Task.checkCancellation()
                let result = try await controller.members(of: initialGroup.name, query: query, offset: offset)
                guard id == loadID, controller.session == session else { return }
                if result.total > 4096 { throw CoreControlFailure.tooLarge }
                loaded += result.items
                if let next = result.nextOffset { offset = next; continue }
                page = result; items = loaded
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
            page = result; items += result.items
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
                let label = Self.failureLabel(for: error)
                delays[name] = .failed(label)
                sharedDelays[name] = .failed(label)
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
                            return MeasuredNode(name: name, value: .failed(Self.failureLabel(for: error)))
                        }
                    }
                }
                while next < min(3, names.count) { submit(names[next]); next += 1 }
                while let result = await tasks.next() {
                    guard !Task.isCancelled, controller.session == session, viewID == loadID else { tasks.cancelAll(); return }
                    delays[result.name] = result.value
                    switch result.value {
                    case .measured(let ms):
                        sharedDelays[result.name] = .measured(ms)
                        if group.selected == result.name {
                            sharedDelays[groupName] = .measured(ms)
                        }
                    case .failed(let label):
                        sharedDelays[result.name] = .failed(label)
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
