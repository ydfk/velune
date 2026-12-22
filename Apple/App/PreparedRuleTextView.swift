import SwiftUI

struct PreparedRuleTextView: View {
    let member: FrozenRuleMember
    @State private var controller: PreparedRuleController
    @State private var visible = false
    @Environment(\.scenePhase) private var scenePhase
    private struct ReadKey: Hashable { let visible: Bool; let active: Bool }
    init(provider: any PreparedRuleProviding, binding: PreparedRuleBinding, providerID: String, member: FrozenRuleMember) {
        self.member = member
        _controller = State(initialValue: PreparedRuleController(provider: provider, binding: binding, providerID: providerID, kind: .text(index: member.index, bytes: member.totalBytes)))
    }
    var body: some View {
        ScrollViewReader { scroll in
            Form {
                Section { Text("显示这份准备快照的完整条目，每次保留当前一段。不可见控制字符以 \\u{…} 显示；这是准备内容，不是运行命中记录。").foregroundStyle(.secondary) }
                if let failure = controller.failure {
                    Section { Text(failure).foregroundStyle(.secondary).accessibilityIdentifier("prepared-text-error")
                        if controller.readAt != nil { Text("仍显示上次读取的文本段。").foregroundStyle(.secondary) } }
                }
                if controller.loading { Section { ProgressView("正在核对完整条目…")
                    Button("取消读取", role: .cancel) { controller.cancelRead() }.accessibilityIdentifier("prepared-text-cancel") } }
                if controller.stale {
                    Section { ContentUnavailableView("准备记录已变化", systemImage: "arrow.triangle.2.circlepath", description: Text("请返回配置资源，重新读取后再打开。")).frame(maxWidth: .infinity, alignment: .center) }
                }
                if let text = controller.text {
                    Section {
                        LabeledContent("原始条目序号", value: (member.index + 1).formatted())
                        LabeledContent("完整条目字节", value: text.totalBytes.formatted())
                        LabeledContent("当前范围", value: text.text.isEmpty ? "空条目" : "\(text.offset + 1)–\(text.offset + text.text.utf8.count)")
                            .accessibilityIdentifier("prepared-text-range")
                        if let readAt = controller.readAt { LabeledContent("读取时间", value: readAt.displayDateTime) }
                    }.id("prepared-text-start")
                    Section {
                        Button("上一段") { Task { await controller.back() } }.disabled(!controller.canGoBack || controller.loading).accessibilityIdentifier("prepared-text-back")
                        Button("下一段") { Task { await controller.next() } }.disabled(!controller.canGoNext || controller.loading).accessibilityIdentifier("prepared-text-next")
                    }
                    Section("完整条目") {
                        Text(text.text.isEmpty ? "此条目为空" : text.displayText).font(.body.monospaced()).textSelection(.enabled)
                            .accessibilityIdentifier("prepared-text-content")
                    }
                }
            }.formStyle(.grouped).navigationTitle("完整规则条目")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar { Button("重新读取", systemImage: "arrow.clockwise") { Task { await controller.resume() } }
                .disabled(controller.stale || controller.loading).accessibilityIdentifier("prepared-text-refresh") }
            .onChange(of: controller.offset) { old, new in if old != new { scroll.scrollTo("prepared-text-start", anchor: .top) } }
        }
        .onAppear { visible = true }
        .onDisappear { visible = false; controller.close() }
        .onChange(of: scenePhase) { _, phase in if phase != .active { controller.close() } }
        .task(id: ReadKey(visible: visible, active: scenePhase == .active)) {
            guard visible, scenePhase == .active else { return }; await controller.resume()
        }
    }
}
