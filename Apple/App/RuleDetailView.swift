import SwiftUI

private struct RuleDetailSnapshot {
    let source: ProviderReport
    let scope: CoreRuleScope
    let rule: CoreRule
    let readAt: Date?
}
struct RuleDetailView: View {
    let driver: any CoreControlling
    let report: ProviderReport?
    @State private var snapshot: RuleDetailSnapshot
    private var expected: ProviderReport { snapshot.source }
    private var scope: CoreRuleScope { snapshot.scope }
    private var rule: CoreRule { snapshot.rule }
    private var readAt: Date? { snapshot.readAt }
    let simulationNotice: String?
    init(driver: any CoreControlling, report: ProviderReport?, expected: ProviderReport, scope: CoreRuleScope, rule: CoreRule, readAt: Date?, simulationNotice: String?) {
        self.driver = driver; self.report = report; self.simulationNotice = simulationNotice
        _snapshot = State(initialValue: RuleDetailSnapshot(source: expected, scope: scope, rule: rule, readAt: readAt))
    }
    var body: some View {
        Form {
            Section { Text("显示打开时的列表摘要；返回刷新查看最新计数。命中数来自内核统计，不代表完整访问历史。").foregroundStyle(.secondary)
                if report != expected { Text("运行会话已变化，不能继续读取此条目的字段或子规则。").foregroundStyle(.secondary) } }
            Section("规则摘要") {
                LabeledContent("列表", value: scope.title)
                LabeledContent("顺序", value: (rule.index + 1).formatted())
                LabeledContent("类型", value: rule.type)
                LabeledContent("条件", value: rule.conditionTitle).textSelection(.enabled)
                LabeledContent(rule.subScopeID == nil ? "目标策略" : "转入子规则", value: rule.target).textSelection(.enabled)
                if let readAt { LabeledContent("读取时间", value: readAt.displayDateTime) }
                if rule.truncated { Text("列表摘要包含缩略或控制字符替换；以下入口可逐段查看完整字段。").foregroundStyle(.secondary) }
            }
            Section("内核统计") {
                if let count = rule.hitCount, let disabled = rule.disabled {
                    LabeledContent("读取时命中", value: count.formatted())
                    LabeledContent("读取时状态", value: disabled ? "停用" : "启用")
                } else { Text("内核未为此条目提供独立统计。").foregroundStyle(.secondary) }
            }
            Section("完整字段") {
                NavigationLink("完整条件") { RuleTextView(driver: driver, report: report, expected: expected, scopeID: scope.id, ruleIndex: rule.index, field: .payload) }
                    .accessibilityIdentifier("rule-full-payload")
                NavigationLink("完整目标名称") { RuleTextView(driver: driver, report: report, expected: expected, scopeID: scope.id, ruleIndex: rule.index, field: .target) }
                    .accessibilityIdentifier("rule-full-target")
                if let sub = rule.subScopeID {
                    NavigationLink("查看子规则") { RuleBrowserView(driver: driver, report: report, simulationNotice: simulationNotice, kind: .rules(sub), expected: expected) }
                        .accessibilityIdentifier("rule-open-sub")
                }
            }.disabled(report != expected)
        }.formStyle(.grouped).navigationTitle("规则详情")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
    }
}
