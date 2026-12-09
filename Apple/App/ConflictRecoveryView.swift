import SwiftUI

struct ConflictRecoveryListView: View {
    @Bindable var model: VeluneAppModel
    var body: some View {
        List {
            Section {
                Text("并发修改不会直接覆盖另一份内容。恢复副本保存在本机，可查看差异并保留为独立配置。")
                    .foregroundStyle(.secondary)
            }
            ForEach(model.conflictRecoveries) { summary in
                NavigationLink { ConflictRecoveryDetailView(model: model, id: summary.id) } label: {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(summary.name).font(.headline)
                        Text(summary.retained ? "已保留为独立配置" : "待确认的恢复副本").font(.subheadline).foregroundStyle(.secondary)
                    }.padding(.vertical, 4)
                }.accessibilityIdentifier("conflict-row-" + summary.id.uuidString)
            }
            if model.conflictRecoveries.isEmpty { ContentUnavailableView("没有恢复副本", systemImage: "doc.on.doc") }
        }.navigationTitle("冲突恢复")
    }
}

private struct ConflictRecoveryDetailView: View {
    @Bindable var model: VeluneAppModel
    let id: UUID
    @State private var preview: ConflictRecoveryPreview?
    @State private var name = ""
    @State private var notice: String?
    @State private var reading = false
    @State private var readToken = UUID()
    private var current: ConflictRecoverySummary? { model.conflictRecoveries.first { $0.id == id } }
    private var stale: Bool { preview?.summary.token != current?.token }

    var body: some View {
        Form {
            if let preview, let current {
                Section("恢复副本") {
                    LabeledContent("状态", value: current.retained ? "已保留" : "待确认").accessibilityIdentifier("recovery-state")
                    if current.retained { Text(current.name).textSelection(.enabled) }
                    else { TextField("保留后的名称", text: $name).accessibilityIdentifier("recovery-name") }
                    if !current.retained {
                        Button("保留为独立配置") {
                            Task {
                                if await model.retainRecovery(preview.summary.token, name: name) { await load() }
                            }
                        }.accessibilityIdentifier("retain-conflict-recovery")
                            .disabled(stale || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                    Button(model.selectedID == id ? "已设为下次连接配置" : "设为下次连接配置") {
                        Task { await model.select(id) }
                    }.disabled(model.selectedID == id).accessibilityIdentifier("select-conflict-recovery")
                    Text("保留不会替换原配置或重启连接；编辑后的副本按其原有同步归属继续排队。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Section("当前资料库版本") {
                    if let originName = current.originName { Text(originName) }
                    else { Text("原配置当前不在本机资料库，恢复副本仍然可用。").foregroundStyle(.secondary) }
                    if preview.currentReadFailed { Text("当前版本暂无法读取；恢复副本仍可单独保留。").foregroundStyle(.secondary) }
                    if let yaml = preview.currentYAML { yamlPreview(yaml, title: "查看当前 YAML") }
                    if let collection = preview.currentCollection { collectionPreview(collection) }
                }
                Section("副本内容") {
                    if preview.currentYAML == preview.copyYAML { Text("YAML 相同；名称、收藏或其他资料可能不同。").foregroundStyle(.secondary) }
                    yamlPreview(preview.copyYAML, title: "查看副本 YAML")
                    collectionPreview(preview.copyCollection)
                    if let record = model.profiles.first(where: { $0.id == id }) {
                        NavigationLink("打开配置详情") { ProfileDetailView(model: model, profile: record) }
                    }
                }
            } else if !reading { ContentUnavailableView("副本暂不可用", systemImage: "doc.questionmark") }
            if let notice { Section { Text(notice).foregroundStyle(.secondary) } }
            if stale { Section { Button("重新读取副本") { Task { await load() } } } }
            if reading { ProgressView("正在读取副本") }
        }
        .formStyle(.grouped)
        .navigationTitle("查看恢复副本")
        .disabled(model.isBusy || reading)
        .toolbar { Button("重新读取", systemImage: "arrow.clockwise") { Task { await load() } }.disabled(reading || model.isBusy) }
        .task(id: current) {
            if preview == nil || preview?.summary.token == current?.token { await load() }
            else { notice = "副本已变化，输入的名称已保留。请重新读取内容后确认。" }
        }
    }
    private func load() async {
        let request = UUID(); readToken = request; reading = true
        defer { if readToken == request { reading = false } }
        do {
            let loaded = try await model.recoveryPreview(id)
            guard !Task.isCancelled, readToken == request else { return }
            preview = loaded
            if name.isEmpty { name = loaded.summary.name }
            notice = nil
        } catch { if readToken == request { notice = AppErrorText.message(error) } }
    }
    private func yamlPreview(_ yaml: Data, title: String) -> some View {
        DisclosureGroup(title) {
            Text(String(decoding: yaml.prefix(64 * 1024), as: UTF8.self))
                .font(.system(.footnote, design: .monospaced)).textSelection(.enabled)
            if yaml.count > 64 * 1024 { Text("这里预览前 64 KiB，完整内容可在配置详情中查看。").font(.footnote).foregroundStyle(.secondary) }
        }
    }
    private func sortTitle(_ order: NodeSortOrder) -> String {
        switch order { case .configuration: "按配置排序"; case .name: "按名称排序"; case .latency: "按延迟排序" }
    }
    private func collectionPreview(_ collection: NodeCollectionSnapshot) -> some View {
        DisclosureGroup("收藏与固定") {
            if collection.favorites.isEmpty && collection.pins.isEmpty && collection.sortOrders.isEmpty { Text("没有收藏或固定记录。").foregroundStyle(.secondary) }
            ForEach(collection.favorites) { item in Label("\(item.node) · \(item.group)", systemImage: "star") }
            ForEach(collection.pins) { pin in Label(pin.name, systemImage: "pin") }
            ForEach(collection.sortOrders.keys.sorted(), id: \.self) { group in
                LabeledContent(group, value: sortTitle(collection.sortOrders[group] ?? .configuration))
            }
        }
    }
}
