import SwiftUI

struct ConnectionListView: View {
    @Bindable var controller: ConnectionController
    let simulationNotice: String?
    @Environment(\.scenePhase) private var scenePhase
    @State private var query = ""
    @State private var automatic = true
    @State private var visible = false
    private struct LoadKey: Hashable {
        let session: UUID?; let revision: UUID?; let query: String; let visible: Bool; let active: Bool
    }
    var body: some View {
        Form {
            if let simulationNotice { Section { Text(simulationNotice).foregroundStyle(.secondary) } }
            if controller.session == nil {
                Section { ContentUnavailableView("尚未连接", systemImage: "arrow.left.arrow.right",
                    description: Text("连接隧道后，可查看当前内核的连接和命中规则。")) }
            } else {
                Section {
                    Toggle("自动刷新", isOn: $automatic).accessibilityIdentifier("connections-auto")
                    if let page = controller.page {
                        LabeledContent("内核活跃连接", value: page.activeTotal.formatted()).accessibilityIdentifier("connections-total")
                        if !query.isEmpty { LabeledContent("匹配连接", value: page.total.formatted()) }
                        LabeledContent("累计上传", value: page.upload.formatted(.byteCount(style: .file)))
                        LabeledContent("累计下载", value: page.download.formatted(.byteCount(style: .file)))
                    }
                    if let date = controller.readAt { LabeledContent("读取时间", value: date.formatted(date: .omitted, time: .standard)) }
                } footer: { Text("流量为本次内核会话累计，不代表订阅账单。列表会随连接变化；继续加载时暂停自动刷新。") }
                if let failure = controller.failure {
                    Section {
                        Text(failure).foregroundStyle(.secondary).accessibilityIdentifier("connections-error")
                        if controller.readAt != nil { Text("仍显示上次读取的记录。").foregroundStyle(.secondary) }
                    }
                }
                if controller.loading && controller.page == nil { Section { ProgressView("正在读取连接…") } }
                if controller.items.isEmpty, !controller.loading, controller.failure == nil, controller.page != nil {
                    Section { ContentUnavailableView(query.isEmpty ? "当前没有活跃连接" : "没有匹配的连接", systemImage: "arrow.left.arrow.right",
                        description: Text(query.isEmpty ? "产生网络流量后刷新查看。" : "尝试其他目标、规则或策略名称。")) }
                }
                Section("连接") {
                    ForEach(controller.items) { item in
                        if let session = controller.session {
                            NavigationLink { ConnectionDetailView(controller: controller, item: item, session: session) } label: {
                                VStack(alignment: .leading, spacing: 5) {
                                    Text(item.destination.isEmpty ? "目标未提供" : item.destination)
                                    Text(item.network.uppercased() + " · " + (item.rule.isEmpty ? "规则未提供" : item.rule))
                                        .font(.caption).foregroundStyle(.secondary)
                                    Text("上传 \(item.upload.formatted(.byteCount(style: .file))) · 下载 \(item.download.formatted(.byteCount(style: .file)))")
                                        .font(.caption).foregroundStyle(.secondary)
                                }.padding(.vertical, 3)
                            }.accessibilityIdentifier("connection-" + item.id)
                        }
                    }
                    if controller.page?.nextCursor != nil {
                        Button("继续加载") { automatic = false; Task { await controller.loadMore() } }
                            .disabled(controller.loading).accessibilityIdentifier("connections-more")
                    }
                }
            }
        }.formStyle(.grouped).navigationTitle("活跃连接")
        .searchable(text: $query, prompt: "搜索目标、规则或策略")
        .toolbar { Button("刷新", systemImage: "arrow.clockwise") { Task { await controller.reload(query: query) } }
            .disabled(controller.session == nil || controller.loading || controller.mutating).accessibilityIdentifier("connections-refresh") }
        .onAppear { visible = true }
        .onDisappear { visible = false; controller.suspend() }
        .task(id: LoadKey(session: controller.session?.sessionID, revision: controller.session?.identity?.revisionID,
                          query: query, visible: visible, active: scenePhase == .active)) {
            guard visible, scenePhase == .active, controller.session != nil else { return }
            do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
            await controller.reload(query: query)
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
                if automatic && !controller.loading && !controller.mutating { await controller.reload(query: query) }
            }
        }
    }
}
