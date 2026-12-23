import SwiftUI

struct ProfileResourceDetailView: View {
    let provider: (any PreparedRuleProviding)?
    let entry: PreparedResourceEntry
    let preparedAt: Date?
    let readAt: Date?
    let binding: PreparedRuleBinding?

    init(entry: PreparedResourceEntry, preparedAt: Date?, readAt: Date?,
         provider: (any PreparedRuleProviding)? = nil, binding: PreparedRuleBinding? = nil) {
        self.entry = entry
        self.preparedAt = preparedAt
        self.readAt = readAt
        self.provider = provider
        self.binding = binding
    }

    var body: some View {
        Form {
            Section {
                LabeledContent("名称", value: entry.descriptor.displayName)
                    .textSelection(.enabled)
                LabeledContent("类型", value: entry.descriptor.kind.title)
                LabeledContent("来源", value: entry.descriptor.sourceType.title)
                LabeledContent("格式", value: entry.descriptor.formatLabel)
                    .accessibilityIdentifier("resource-format")
                if entry.descriptor.kind == .rule {
                    LabeledContent("规则模式", value: behaviorTitle)
                }
            }

            Section("状态") {
                if let preparedAt {
                    LabeledContent("准备时间", value: preparedAt.displayDateTime)
                    if entry.descriptor.kind == .geodata {
                        Text("已校验").accessibilityIdentifier("resource-database-prepared")
                    }
                    if let count = entry.descriptor.preparedPayloadCount {
                        LabeledContent("条目数", value: count.formatted())
                            .accessibilityIdentifier("resource-frozen-count")
                    }
                } else {
                    Text("尚未准备").foregroundStyle(.secondary)
                }
                if let file = entry.file {
                    LabeledContent("文件大小", value: file.byteCount.formatted(.byteCount(style: .file)))
                    DisclosureGroup("SHA-256 校验值") {
                        Text(file.digest)
                            .font(.caption.monospaced())
                            .textSelection(.enabled)
                            .accessibilityIdentifier("resource-file-digest")
                    }
                }
            }

            // 仅对 YAML/文本规则提供只读查看；MRS 与 Geo 二进制文件无法展开查看，直接隐藏入口。
            if entry.descriptor.supportsRulePreview {
                Section {
                    if let provider, let binding, preparedAt != nil {
                        NavigationLink("查看规则内容") {
                            PreparedRulesView(provider: provider, binding: binding, resource: entry.descriptor, preparedAt: preparedAt)
                        }
                        .accessibilityIdentifier("resource-members-link")
                    } else {
                        Text("准备完成后可查看规则内容。")
                            .foregroundStyle(.secondary)
                            .accessibilityIdentifier("resource-members-unprepared")
                    }
                }
            }
        }
        .formStyle(.grouped)
        .navigationTitle(entry.descriptor.displayName)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
    }

    private var behaviorTitle: String {
        switch entry.descriptor.behavior {
        case "domain": return "域名"
        case "ipcidr": return "IP 网段"
        case "classical": return "完整规则"
        default: return "未提供"
        }
    }
}
