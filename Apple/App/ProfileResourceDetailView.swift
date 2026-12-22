import SwiftUI

private struct ResourceDetailSnapshot {
    let entry: PreparedResourceEntry
    let preparedAt: Date?
    let readAt: Date?
    let binding: PreparedRuleBinding?
}
struct ProfileResourceDetailView: View {
    let provider: (any PreparedRuleProviding)?
    @State private var snapshot: ResourceDetailSnapshot
    init(entry: PreparedResourceEntry, preparedAt: Date?, readAt: Date?, provider: (any PreparedRuleProviding)? = nil, binding: PreparedRuleBinding? = nil) {
        self.provider = provider
        _snapshot = State(initialValue: ResourceDetailSnapshot(entry: entry, preparedAt: preparedAt, readAt: readAt, binding: binding))
    }
    var body: some View {
        Form {
            Section { Text("显示打开时核对的准备记录，供下次连接使用；不是当前运行资源的证明。返回重新读取可查看最新准备结果。").foregroundStyle(.secondary) }
            if snapshot.entry.descriptor.kind == .rule {
                Section {
                    if let provider, let binding = snapshot.binding, snapshot.preparedAt != nil {
                        NavigationLink("查看准备的规则条目") {
                            PreparedRulesView(provider: provider, binding: binding, resource: snapshot.entry.descriptor, preparedAt: snapshot.preparedAt)
                        }.accessibilityIdentifier("resource-members-link")
                    } else { Text("准备完成后可查看冻结的规则条目。").foregroundStyle(.secondary).accessibilityIdentifier("resource-members-unprepared") }
                }
            }
            Section("资源声明") {
                LabeledContent("名称", value: snapshot.entry.descriptor.displayName).textSelection(.enabled)
                LabeledContent("类别", value: snapshot.entry.descriptor.kind.title)
                LabeledContent("来源", value: snapshot.entry.descriptor.sourceType.title)
                LabeledContent("格式", value: formatTitle).accessibilityIdentifier("resource-format")
                if snapshot.entry.descriptor.kind == .rule { LabeledContent("规则类型", value: behaviorTitle) }
                if let count = snapshot.entry.descriptor.declaredInlineCount { LabeledContent("声明的内联条目", value: count.formatted()) }
            }
            Section {
                if let time = snapshot.preparedAt {
                    LabeledContent("准备时间", value: time.displayDateTime)
                    if snapshot.entry.descriptor.kind == .geodata {
                        Text("数据库已校验").accessibilityIdentifier("resource-database-prepared")
                    }
                    if let count = snapshot.entry.descriptor.preparedPayloadCount {
                        LabeledContent("冻结内容条目", value: count.formatted()).accessibilityIdentifier("resource-frozen-count")
                    }
                } else { Text("此源版本尚未有经过核对的准备内容。").foregroundStyle(.secondary) }
                if let read = snapshot.readAt { LabeledContent("读取时间", value: read.displayDateTime) }
                if let file = snapshot.entry.file {
                    LabeledContent("文件大小", value: file.byteCount.formatted(.byteCount(style: .file)))
                    Text("SHA-256").font(.caption).foregroundStyle(.secondary)
                    Text(file.digest).font(.body.monospaced()).textSelection(.enabled).accessibilityIdentifier("resource-file-digest")
                } else if snapshot.entry.descriptor.sourceType == .inline { Text("内容随配置内联保存，没有独立下载文件。").foregroundStyle(.secondary) }
            } header: { Text("准备内容") } footer: { Text(snapshot.entry.descriptor.kind == .geodata ? "数据库用于 Geo 规则与 DNS 条件，保留原始二进制；此页不展开数据库记录。更新后重新连接才会使用新结果。下载地址不在这份清单中。" : "条目数来自声明或冻结内容，内核可能合并重复项；这不是命中统计；已准备的规则内容可从独立条目页面只读查看。下载地址、请求头和本地来源路径不在这份清单中。") }
        }.formStyle(.grouped).navigationTitle("资源详情")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
    }
    private var formatTitle: String {
        switch snapshot.entry.descriptor.format { case "dat": "DAT"; case "mmdb": "MMDB"; case "mrs": "MRS"; case "text": "文本"; default: "YAML" }
    }
    private var behaviorTitle: String {
        switch snapshot.entry.descriptor.behavior { case "domain": "域名"; case "ipcidr": "IP 网段"; case "classical": "完整规则"; default: "未提供" }
    }
}
