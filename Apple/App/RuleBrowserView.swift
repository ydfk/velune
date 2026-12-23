import SwiftUI

struct RuleBrowserView: View {
    let driver: any CoreControlling
    let report: ProviderReport?
    let simulationNotice: String?
    @State private var controller: RuleBrowserController
    @State private var query = ""
    @State private var visible = false
    @Environment(\.scenePhase) private var scenePhase
    private struct ReadKey: Hashable { let source: UUID?; let revision: UUID?; let query: String; let visible: Bool; let active: Bool }
    init(driver: any CoreControlling, report: ProviderReport?, simulationNotice: String?, kind: RuleBrowserController.Kind = .scopes, expected: ProviderReport? = nil) {
        self.driver = driver; self.report = report; self.simulationNotice = simulationNotice
        _controller = State(initialValue: RuleBrowserController(driver: driver, kind: kind, expected: expected))
    }
    var body: some View {
        #if os(macOS)
        MacRulesView(driver: driver, report: report, simulationNotice: simulationNotice)
        #else
        Form {
            if let simulationNotice { Section { Text(simulationNotice).foregroundStyle(.secondary) } }
            if controller.sourceChanged {
                Section { ContentUnavailableView("运行会话已变化", systemImage: "arrow.triangle.2.circlepath", description: Text("请返回运行规则页面重新打开。")).frame(maxWidth: .infinity, alignment: .center) }
            } else if controller.session == nil {
                Section { ContentUnavailableView("尚未连接", systemImage: "list.bullet.rectangle", description: Text("连接隧道后，可读取当前内核已加载的规则。")).frame(maxWidth: .infinity, alignment: .center) }
            } else {
                if let date = controller.readAt {
                    Section {
                        if isScopes {
                            LabeledContent("已加载的规则列表", value: controller.scopeTotal.formatted()).accessibilityIdentifier("rule-scope-total")
                            if !query.isEmpty { LabeledContent("匹配子规则列表", value: max(0, controller.total - 1).formatted()) }
                        } else if let scope = controller.scope {
                            LabeledContent("规则列表", value: scope.title)
                            if !query.isEmpty { LabeledContent("列表规则数", value: scope.ruleCount.formatted()) }
                            LabeledContent("匹配规则", value: controller.total.formatted()).accessibilityIdentifier("rule-total")
                            if let mode = controller.mode { LabeledContent("读取时模式", value: modeTitle(mode)) }
                            if scope.id > 0, let source = controller.session {
                                NavigationLink("完整列表名称") { RuleTextView(driver: driver, report: report, expected: source, scopeID: scope.id, ruleIndex: nil, field: .scopeName) }
                            }
                        }
                        LabeledContent("已显示", value: (isScopes ? controller.scopes.count : controller.rules.count).formatted()).accessibilityIdentifier("rule-loaded")
                    } footer: {
                        Text(isScopes ? "主规则和子规则 · \(date.displayClock) 更新" : "按配置顺序排列，仅规则模式按此匹配。规则集显示引用。")
                    }
                }
                if controller.loading && controller.readAt == nil { Section { ProgressView("正在读取规则…") } }
                if let failure = controller.failure {
                    Section { Text(failure).foregroundStyle(.secondary).accessibilityIdentifier("rule-error")
                        if controller.readAt != nil { Text("仍显示本次搜索上次读取的内容。").foregroundStyle(.secondary) } }
                }
                if isScopes { scopes } else { rules }
                if controller.nextOffset != nil {
                    Section { Button("继续加载") { Task { await controller.more() } }
                            .disabled(controller.loading).accessibilityIdentifier("rule-more") }
                }
            }
        }.formStyle(.grouped).navigationTitle(isScopes ? "运行规则" : "规则列表")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .searchable(text: $query, prompt: isScopes ? "搜索子规则名称" : "搜索类型、完整条件或目标")
        .toolbar { Button("刷新", systemImage: "arrow.clockwise") { Task { await controller.reload(query: query) } }
            .disabled(controller.session == nil || controller.loading).accessibilityIdentifier("rule-refresh") }
        .onChange(of: report, initial: true) { _, value in controller.bind(value) }
        .onAppear { visible = true }
        .onDisappear { visible = false; controller.suspend() }
        .task(id: ReadKey(source: controller.session?.sessionID, revision: controller.session?.identity?.revisionID, query: query, visible: visible, active: scenePhase == .active)) {
            guard visible, scenePhase == .active else { return }
            do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
            await controller.reload(query: query)
        }
        #endif
    }
    private var isScopes: Bool { controller.kind == .scopes }
    @ViewBuilder private var scopes: some View {
        if let source = controller.session {
            Section("主规则") {
                ForEach(controller.scopes.filter { $0.id == 0 }) { scope in scopeLink(scope, source: source) }
            }
            if controller.scopes.contains(where: { $0.id > 0 }) {
                Section("子规则列表") {
                    ForEach(controller.scopes.filter { $0.id > 0 }) { scope in scopeLink(scope, source: source) }
                }
            }
            if !query.isEmpty, controller.total == 1, controller.readAt != nil, !controller.loading, controller.failure == nil {
                Section { Text("没有匹配的子规则列表，主规则入口仍保留。").foregroundStyle(.secondary) }
            }
        }
    }
    private func scopeLink(_ scope: CoreRuleScope, source: ProviderReport) -> some View {
        NavigationLink {
            RuleBrowserView(driver: driver, report: report, simulationNotice: simulationNotice, kind: .rules(scope.id), expected: source)
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                Text(scope.title)
                Text("\(scope.ruleCount.formatted()) 条规则").font(.caption).foregroundStyle(.secondary)
                if scope.truncated { Text("名称摘要已缩略，完整名称可在列表内查看。").font(.caption).foregroundStyle(.secondary) }
            }.padding(.vertical, 3)
        }.accessibilityIdentifier("rule-scope-" + String(scope.id))
    }
    @ViewBuilder private var rules: some View {
        if controller.rules.isEmpty, controller.readAt != nil, !controller.loading, controller.failure == nil {
            Section { ContentUnavailableView(query.isEmpty ? "此列表没有规则" : "没有匹配的规则", systemImage: "list.bullet.rectangle",
                description: Text(query.isEmpty ? "这是内核报告的已加载列表。" : "尝试其他类型、条件或策略名称。")).frame(maxWidth: .infinity, alignment: .center) }
        }
        Section {
            ForEach(controller.rules) { item in
                if let scope = controller.scope, let source = controller.session {
                    NavigationLink {
                        RuleDetailView(driver: driver, report: report, expected: source, scope: scope, rule: item, readAt: controller.readAt, simulationNotice: simulationNotice)
                    } label: {
                        VStack(alignment: .leading, spacing: 5) {
                            Text("\(item.index + 1) · \(item.type)").font(.caption).foregroundStyle(.secondary)
                            Text(item.conditionTitle).foregroundStyle(.primary)
                            Text("目标：" + item.target).font(.caption).foregroundStyle(.secondary)
                            if item.disabled == true { Text("内核标记为停用").font(.caption).foregroundStyle(.secondary) }
                        }.frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 3)
                    }.accessibilityIdentifier("rule-entry-" + String(item.index))
                }
            }
        } header: { Text("匹配顺序") } footer: { Text("读取不执行匹配、解析地址或更新资源。长字段和不可见控制字符的列表摘要可能缩略，完整字段可分段查看；解析结果不是原始 YAML，也未包含全部原始参数。") }
    }
    private func modeTitle(_ mode: ProxyMode) -> String { switch mode { case .rule: "规则"; case .global: "全局"; case .direct: "直连" } }
}
