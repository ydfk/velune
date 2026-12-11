import SwiftUI

struct RuleTextView: View {
    let report: ProviderReport?
    @State private var controller: RuleTextController
    @State private var visible = false
    @Environment(\.scenePhase) private var scenePhase
    private struct ReadKey: Hashable { let visible: Bool; let active: Bool; let source: Bool }
    init(driver: any CoreControlling, report: ProviderReport?, expected: ProviderReport, scopeID: Int, ruleIndex: Int?, field: CoreRuleField) {
        self.report = report; _controller = State(initialValue: RuleTextController(driver: driver, expected: expected, scopeID: scopeID, ruleIndex: ruleIndex, field: field))
    }
    var body: some View {
        ScrollViewReader { scroll in
            Form {
                Section { Text("完整字段分段显示，每次保留当前一段；不可见控制字符以 \\u{…} 形式显示。这里是内核解析结果，不是可直接复原的原始 YAML。").foregroundStyle(.secondary) }
                if let failure = controller.failure { Section { Text(failure).foregroundStyle(.secondary).accessibilityIdentifier("rule-text-error") } }
                if controller.loading { Section { ProgressView("正在读取字段…") } }
                if let page = controller.page {
                    Section {
                        LabeledContent("字段字节数", value: page.totalBytes.formatted())
                        LabeledContent("当前范围", value: page.text.isEmpty ? "空字段" : "\(page.offset + 1)–\(page.offset + page.text.utf8.count)")
                            .accessibilityIdentifier("rule-text-range")
                    }.id("field-start")
                    Section(controller.field.title) {
                        Text(page.text.isEmpty ? "此字段为空" : page.displayText).font(.body.monospaced()).textSelection(.enabled)
                            .accessibilityIdentifier("rule-text-content")
                    }
                    Section {
                        Button("上一段") { Task { await controller.back() } }.disabled(!controller.canGoBack || controller.loading).accessibilityIdentifier("rule-text-back")
                        Button("下一段") { Task { await controller.next() } }.disabled(page.nextOffset == nil || controller.loading).accessibilityIdentifier("rule-text-next")
                    }
                }
            }.formStyle(.grouped).navigationTitle(controller.field.title)
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar { Button("刷新", systemImage: "arrow.clockwise") { Task { await controller.reload() } }.disabled(!controller.active || controller.loading) }
            .onChange(of: controller.page?.offset) { old, value in
                if old != nil, value != nil, old != value { scroll.scrollTo("field-start", anchor: .top) }
            }
        }
        .onChange(of: report, initial: true) { _, value in controller.bind(value) }
        .onAppear { visible = true }
        .onDisappear { visible = false; controller.suspend() }
        .task(id: ReadKey(visible: visible, active: scenePhase == .active, source: controller.active)) {
            guard visible, scenePhase == .active else { return }; await controller.reload()
        }
    }
}
