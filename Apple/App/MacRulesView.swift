#if os(macOS)
import SwiftUI

/// macOS 桌面端规则视图：支持域名/IP 实时命中测试、正则搜索高亮与高密度分列列表。
struct MacRulesView: View {
    let driver: any CoreControlling
    let report: ProviderReport?
    let simulationNotice: String?

    @State private var scopeController: RuleBrowserController
    @State private var listController: RuleBrowserController
    @State private var selectedScopeID = 0
    @State private var query = ""
    @State private var useRegex = false
    @State private var matchInput = ""
    @State private var matchNetwork = "tcp"
    @State private var testingMatch = false
    @State private var matchResult: CoreRuleMatchResult?
    @State private var matchError: String?
    @State private var selectedRule: CoreRule?
    @Environment(\.scenePhase) private var scenePhase

    init(driver: any CoreControlling, report: ProviderReport?, simulationNotice: String?) {
        self.driver = driver
        self.report = report
        self.simulationNotice = simulationNotice
        _scopeController = State(initialValue: RuleBrowserController(driver: driver, kind: .scopes))
        _listController = State(initialValue: RuleBrowserController(driver: driver, kind: .rules(0)))
    }

    var body: some View {
        VStack(spacing: 0) {
            if report?.isReady != true {
                ContentUnavailableView(
                    "尚未连接",
                    systemImage: "list.bullet.rectangle",
                    description: Text("连接代理后即可搜索规则、使用正则表达式筛选，并测试指定域名或 IP 命中的规则。")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ruleMatchCard
                Divider()
                searchToolbar
                Divider()
                rulesTableHeader
                Divider()
                rulesListBody
            }
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .navigationTitle("规则")
        .onChange(of: report, initial: true) { _, value in
            scopeController.bind(value)
            listController.bind(value)
            if value?.isReady != true {
                matchResult = nil
                matchError = nil
            }
        }
        .task(id: scopeLoadKey) {
            guard report?.isReady == true, scenePhase == .active else { return }
            await scopeController.reload(query: "")
        }
        .task(id: listLoadKey) {
            guard report?.isReady == true, scenePhase == .active else { return }
            do { try await Task.sleep(for: .milliseconds(220)) } catch { return }
            await listController.reload(query: query, regex: useRegex)
        }
        .sheet(item: $selectedRule) { rule in
            if let scope = listController.scope, let source = listController.session {
                NavigationStack {
                    RuleDetailView(
                        driver: driver,
                        report: report,
                        expected: source,
                        scope: scope,
                        rule: rule,
                        readAt: listController.readAt,
                        simulationNotice: simulationNotice
                    )
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("关闭") { selectedRule = nil }
                        }
                    }
                }
                .frame(minWidth: 520, minHeight: 420)
            }
        }
    }

    private var scopeLoadKey: String {
        report?.sessionID?.uuidString ?? "none"
    }

    private var listLoadKey: String {
        "\(report?.sessionID?.uuidString ?? "none")|\(selectedScopeID)|\(useRegex)|\(query)"
    }

    private var ruleMatchCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Label("规则命中测试", systemImage: "scope")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                if let simulationNotice {
                    Text(simulationNotice).font(.caption).foregroundStyle(.secondary)
                }
            }

            HStack(spacing: 8) {
                TextField("输入域名、URL 或 IP（如 example.com 或 8.8.8.8）", text: $matchInput)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { runMatch() }

                Picker("协议", selection: $matchNetwork) {
                    Text("TCP").tag("tcp")
                    Text("UDP").tag("udp")
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 96)

                Button {
                    runMatch()
                } label: {
                    if testingMatch { ProgressView().controlSize(.small) }
                    else { Text("测试命中") }
                }
                .buttonStyle(.borderedProminent)
                .tint(Color("VeluneAccent"))
                .disabled(matchInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || testingMatch)
            }

            if let matchError {
                Text(matchError).font(.caption).foregroundStyle(.red)
            } else if let result = matchResult {
                matchResultBanner(result)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(.bar)
    }

    private func matchResultBanner(_ result: CoreRuleMatchResult) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: result.matched ? "checkmark.circle.fill" : "questionmark.circle.fill")
                    .foregroundStyle(result.matched ? .green : .orange)
                if result.matched {
                    if result.ruleType != "DirectMode" && result.ruleType != "GlobalMode" {
                        Text("#\(result.ruleIndex + 1)")
                            .font(.caption.monospacedDigit().weight(.semibold))
                            .foregroundStyle(.secondary)
                    }
                    Text(result.ruleType)
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(Color("VeluneAccent").opacity(0.14), in: Capsule())
                    if !result.rulePayload.isEmpty {
                        Text(result.rulePayload)
                            .font(.callout.monospaced())
                            .textSelection(.enabled)
                    }
                    Image(systemName: "arrow.right")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                    Text(result.chains.isEmpty ? result.adapter : result.chains.joined(separator: " → "))
                        .font(.callout.weight(.medium))
                        .foregroundStyle(Color("VeluneAccent"))
                        .textSelection(.enabled)
                } else {
                    Text("未命中任何规则：\(result.target)")
                        .font(.callout)
                }
                Spacer(minLength: 4)
            }
            if let note = result.note, !note.isEmpty {
                Text(note).font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(10)
        .background(Color(nsColor: .controlBackgroundColor), in: .rect(cornerRadius: 8, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(.primary.opacity(0.08))
                .allowsHitTesting(false)
        }
    }

    private var searchToolbar: some View {
        HStack(spacing: 10) {
            if scopeController.scopes.count > 1 {
                Picker("规则列表", selection: $selectedScopeID) {
                    ForEach(scopeController.scopes) { scope in
                        Text("\(scope.title) (\(scope.ruleCount))").tag(scope.id)
                    }
                }
                .labelsHidden()
                .frame(maxWidth: 220)
                .onChange(of: selectedScopeID) { _, newValue in
                    let next = RuleBrowserController(driver: driver, kind: .rules(newValue))
                    next.bind(report)
                    listController = next
                }
            }

            HStack(spacing: 6) {
                TextField(useRegex ? "正则表达式筛选（如 ^DomainSuffix.*google）" : "搜索类型、条件或目标策略…", text: $query)
                    .textFieldStyle(.roundedBorder)
                Toggle("正则", isOn: $useRegex)
                    .toggleStyle(.button)
                    .controlSize(.small)
                    .help("启用正则表达式匹配规则")
            }

            Spacer(minLength: 8)

            if listController.readAt != nil {
                Text("共 \(listController.total.formatted()) 条 · 已载入 \(listController.rules.count)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            Button {
                Task { await listController.reload(query: query, regex: useRegex) }
            } label: {
                Image(systemName: "arrow.clockwise")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(listController.loading)
            .help("刷新规则")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
    }

    private var rulesTableHeader: some View {
        HStack(spacing: 12) {
            Text("#").frame(width: 48, alignment: .trailing)
            Text("类型").frame(width: 112, alignment: .leading)
            Text("匹配条件").frame(maxWidth: .infinity, alignment: .leading)
            Text("目标策略").frame(width: 190, alignment: .leading)
            Text("命中").frame(width: 64, alignment: .trailing)
        }
        .font(.caption.weight(.semibold))
        .foregroundStyle(.secondary)
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.6))
    }

    @ViewBuilder
    private var rulesListBody: some View {
        if let failure = listController.failure {
            HStack {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                Text(failure).font(.callout).foregroundStyle(.secondary)
                Spacer()
            }
            .padding(14)
        }
        if listController.loading && listController.rules.isEmpty {
            ProgressView("正在读取规则…")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if listController.rules.isEmpty && listController.readAt != nil {
            ContentUnavailableView(
                query.isEmpty ? "此列表没有规则" : "没有匹配的规则",
                systemImage: "list.bullet.rectangle",
                description: Text(useRegex ? "请检查正则表达式语法或放宽匹配条件。" : "尝试其他关键词。")
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(listController.rules) { rule in
                        ruleRow(rule)
                        Divider()
                    }
                    if listController.nextOffset != nil {
                        Button("继续加载更多规则") {
                            Task { await listController.more() }
                        }
                        .buttonStyle(.bordered)
                        .disabled(listController.loading)
                        .padding(.vertical, 14)
                    }
                }
            }
        }
    }

    private func ruleRow(_ rule: CoreRule) -> some View {
        let targetParts = EmojiNameParts.split(rule.target)
        return Button {
            selectedRule = rule
        } label: {
            HStack(spacing: 12) {
                Text("\(rule.index + 1)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .frame(width: 48, alignment: .trailing)

                Text(rule.type)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(.primary.opacity(0.06), in: Capsule())
                    .frame(width: 112, alignment: .leading)

                HighlightedText(text: rule.conditionTitle, query: query, isRegex: useRegex, highlightColor: Color("VeluneAccent"))
                    .font(.callout.monospaced())
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: .infinity, alignment: .leading)

                HStack(spacing: 5) {
                    if let emoji = targetParts.emoji {
                        Text(emoji).font(.system(size: 13))
                    }
                    HighlightedText(text: targetParts.title, query: query, isRegex: useRegex, highlightColor: Color("VeluneAccent"))
                        .font(.callout)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                .frame(width: 190, alignment: .leading)

                Text(rule.hitCount.map { $0.formatted() } ?? "—")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .frame(width: 64, alignment: .trailing)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 7)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .opacity(rule.disabled == true ? 0.55 : 1)
    }

    private func runMatch() {
        let trimmed = matchInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        testingMatch = true
        matchError = nil
        matchResult = nil
        Task {
            defer { testingMatch = false }
            let outcome = await listController.match(target: trimmed, network: matchNetwork)
            switch outcome {
            case .success(let value):
                matchResult = value
            case .failure(let error):
                matchError = RuleBrowserController.message(error)
            }
        }
    }
}
#endif
