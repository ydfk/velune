import SwiftUI

struct PreparedRulesView: View {
    let provider: any PreparedRuleProviding
    let binding: PreparedRuleBinding
    let resource: ResourceDescriptor
    let preparedAt: Date?
    @State private var controller: PreparedRuleController
    @State private var query = ""
    @State private var visible = false
    @Environment(\.scenePhase) private var scenePhase
    private struct ReadKey: Hashable { let visible: Bool; let active: Bool; let query: String }
    init(provider: any PreparedRuleProviding, binding: PreparedRuleBinding, resource: ResourceDescriptor, preparedAt: Date?) {
        self.provider = provider; self.binding = binding; self.resource = resource; self.preparedAt = preparedAt
        _controller = State(initialValue: PreparedRuleController(provider: provider, binding: binding, providerID: resource.id, expectedCount: resource.preparedPayloadCount))
    }
    var body: some View {
        ScrollViewReader { scroll in
            Form {
                Section {
                    Text("查看准备快照中的规则条目，供下次连接使用；不是当前运行成员或命中记录。搜索完整条目，每次只保留一页。").foregroundStyle(.secondary)
                    #if DEBUG && targetEnvironment(simulator)
                    if ResourceUITestSupport.enabled { Text("合成资源测试，使用实际缓存与内核桥接，不建立系统隧道。").foregroundStyle(.secondary) }
                    #endif
                }
                Section {
                    LabeledContent("资源", value: resource.displayName)
                    if let preparedAt { LabeledContent("准备时间", value: preparedAt.displayDateTime) }
                    if let page = controller.page {
                        LabeledContent("资源条目", value: page.memberTotal.formatted())
                        LabeledContent("匹配条目", value: page.total.formatted()).accessibilityIdentifier("prepared-rules-total")
                        LabeledContent("当前范围", value: page.items.isEmpty ? "0" : "\(controller.offset + 1)–\(controller.offset + page.items.count)")
                            .accessibilityIdentifier("prepared-rules-range")
                    }
                    if let readAt = controller.readAt { LabeledContent("读取时间", value: readAt.displayDateTime) }
                }.id("prepared-rules-start")
                if let failure = controller.failure {
                    Section { Text(failure).foregroundStyle(.secondary).accessibilityIdentifier("prepared-rules-error")
                        if controller.readAt != nil { Text("仍显示本次搜索上次读取的页面。").foregroundStyle(.secondary) } }
                }
                if controller.loading {
                    Section { ProgressView("正在核对规则条目…")
                        Button("取消读取", role: .cancel) { controller.cancelRead() }.accessibilityIdentifier("prepared-rules-cancel") }
                }
                if controller.stale {
                    Section { ContentUnavailableView("准备记录已变化", systemImage: "arrow.triangle.2.circlepath", description: Text("请返回配置资源，重新读取后再打开。")).frame(maxWidth: .infinity, alignment: .center) }
                } else if let page = controller.page {
                    Section {
                        Button("上一页") { Task { await controller.back() } }.disabled(!controller.canGoBack || controller.loading).accessibilityIdentifier("prepared-rules-back")
                        Button("下一页") { Task { await controller.next() } }.disabled(!controller.canGoNext || controller.loading).accessibilityIdentifier("prepared-rules-next")
                    }
                    if page.items.isEmpty {
                        Section { ContentUnavailableView(query.isEmpty ? "此资源没有规则条目" : "没有匹配的条目", systemImage: "list.bullet.rectangle",
                            description: Text(query.isEmpty ? "这是该准备快照的实际读取结果。" : "尝试其他完整条目关键词。")).frame(maxWidth: .infinity, alignment: .center) }
                    } else {
                        Section {
                            ForEach(page.items) { item in
                                NavigationLink {
                                    PreparedRuleTextView(provider: provider, binding: binding, providerID: resource.id, member: item)
                                } label: {
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text("第 \(item.index + 1) 条").font(.caption).foregroundStyle(.secondary)
                                        Text(item.preview.isEmpty ? "空条目" : item.preview)
                                        if item.truncated { Text("预览已缩略或替代不可见字符，打开查看完整条目。").font(.caption).foregroundStyle(.secondary) }
                                    }.padding(.vertical, 3)
                                }.disabled(controller.loading).accessibilityIdentifier("prepared-rule-" + String(item.index))
                            }
                        }
                    }
                }
            }.formStyle(.grouped).navigationTitle("准备的规则条目")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .searchable(text: $query, prompt: "搜索完整规则条目")
            .toolbar { Button("重新读取", systemImage: "arrow.clockwise") { Task { await controller.resume(query: query) } }
                .disabled(controller.stale || controller.loading).accessibilityIdentifier("prepared-rules-refresh") }
            .onChange(of: controller.offset) { old, new in if old != new { scroll.scrollTo("prepared-rules-start", anchor: .top) } }
        }
        .onChange(of: query) { _, value in controller.changeQuery(value) }
        .onAppear { visible = true }
        .onDisappear { visible = false; controller.close() }
        .onChange(of: scenePhase) { _, phase in if phase != .active { controller.close() } }
        .task(id: ReadKey(visible: visible, active: scenePhase == .active, query: query)) {
            guard visible, scenePhase == .active else { return }
            do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
            await controller.resume(query: query)
        }
    }
}
