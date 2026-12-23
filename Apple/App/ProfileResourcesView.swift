import SwiftUI

struct ProfileResourcesView: View {
    private let preparation: any ProfileResourceProviding
    private let localProvider: (any LocalResourceProviding)?
    private let ruleProvider: (any PreparedRuleProviding)?
    let profile: ProfileRecord
    let onPrepared: @MainActor () async -> Void
    @State private var controller: ProfileResourceController
    @State private var query = ""

    init(provider: any ProfileResourceProviding, profile: ProfileRecord, onPrepared: @escaping @MainActor () async -> Void) {
        self.preparation = provider
        self.localProvider = provider as? any LocalResourceProviding
        self.profile = profile
        self.ruleProvider = provider as? any PreparedRuleProviding
        self.onPrepared = onPrepared
        _controller = State(initialValue: ProfileResourceController(provider: provider))
    }

    var body: some View {
        Form {
            #if DEBUG && targetEnvironment(simulator)
            if ResourceUITestSupport.enabled {
                Section { Text("合成资源下载测试，不访问公网或 iCloud。").foregroundStyle(.secondary) }
            }
            #endif

            if let localProvider, controller.inventory?.entries.contains(where: { $0.descriptor.sourceType == .file }) == true {
                Section {
                    NavigationLink("本地资源附件") {
                        LocalResourceView(profile: profile, provider: localProvider, preparation: preparation, onChanged: onPrepared)
                    }
                    .accessibilityIdentifier("local-resource-link")
                }
            }

            Section {
                if let inventory = controller.inventory {
                    LabeledContent("资源数量", value: inventory.entries.count.formatted())
                        .accessibilityIdentifier("resource-count")
                    if let preparedAt = inventory.preparedAt {
                        LabeledContent("准备时间", value: preparedAt.displayDateTime)
                            .accessibilityIdentifier("resource-prepared-at")
                    }
                }
                Button(controller.inventory?.preparedAt == nil ? "准备资源" : "更新资源", systemImage: "arrow.down.circle") {
                    Task {
                        await controller.refreshResources()
                        if controller.updated { await onPrepared() }
                    }
                }
                .disabled(controller.loading || controller.updating || controller.failure == .notFound || controller.failure == .sourceChanged)
                .accessibilityIdentifier("resource-update")

                if controller.loading { ProgressView("正在读取…") }
                if controller.updating {
                    ProgressView("正在下载并校验资源…")
                    Button("取消", role: .cancel) { controller.cancelUpdate() }
                        .accessibilityIdentifier("resource-cancel")
                }
            }

            if let failure = controller.failure {
                Section {
                    Text(failure.message)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("resource-error")
                }
            }
            if controller.updated {
                Section {
                    Text("资源已更新，重新连接后生效。")
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("resource-updated")
                }
            }

            if let inventory = controller.inventory {
                if inventory.entries.isEmpty {
                    Section {
                        ContentUnavailableView("无外部或内联资源", systemImage: "shippingbox")
                            .frame(maxWidth: .infinity, alignment: .center)
                    }
                } else {
                    Section("资源列表") {
                        ForEach(inventory.entries.filter { query.isEmpty || $0.descriptor.name.localizedCaseInsensitiveContains(query) }) { entry in
                            NavigationLink {
                                ProfileResourceDetailView(
                                    entry: entry,
                                    preparedAt: inventory.preparedAt,
                                    readAt: controller.readAt,
                                    provider: ruleProvider,
                                    binding: inventory.preparedRevisionID.map {
                                        PreparedRuleBinding(
                                            profileID: inventory.profileID,
                                            sourceRevisionID: inventory.sourceRevisionID,
                                            preparedRevisionID: $0
                                        )
                                    }
                                )
                            } label: {
                                resourceRow(entry)
                            }
                            .accessibilityIdentifier("profile-resource-" + entry.id)
                        }
                    }
                }
            }
        }
        .formStyle(.grouped)
        .navigationTitle("配置资源")
        .searchable(text: $query, prompt: "搜索资源")
        .task(id: profile.revisionID) {
            await controller.bind(profileID: profile.id, sourceRevisionID: profile.revisionID)
        }
        .onDisappear { controller.close() }
    }

    private func resourceRow(_ entry: PreparedResourceEntry) -> some View {
        let formatLabel = entry.descriptor.formatLabel
        let statusText: String
        if let count = entry.descriptor.preparedPayloadCount {
            statusText = "\(count.formatted()) 条"
        } else if let file = entry.file {
            statusText = file.byteCount.formatted(.byteCount(style: .file))
        } else {
            statusText = entry.descriptor.sourceType.title
        }
        return HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text(entry.descriptor.displayName)
                    .lineLimit(1)
                Text("\(entry.descriptor.kind.title) · \(statusText)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 6)
            Text(formatLabel)
                .font(.caption2.weight(.medium))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(.primary.opacity(0.06), in: Capsule())
        }
        .padding(.vertical, 2)
    }
}

extension ResourceDescriptor {
    var formatLabel: String {
        switch format {
        case "dat": return "DAT"
        case "mmdb": return "MMDB"
        case "mrs": return "MRS"
        case "text": return "文本"
        default: return "YAML"
        }
    }

    /// 仅可读文本/YAML 规则集支持在线展开浏览；MRS 与 Geo 二进制文件不提供查看入口。
    var supportsRulePreview: Bool {
        kind == .rule && (format == "yaml" || format == "text")
    }
}

extension ResourceDescriptor.Kind {
    var title: String { switch self { case .proxy: "节点资源"; case .rule: "规则资源"; case .geodata: "Geo 数据库" } }
}

extension ResourceDescriptor.Source {
    var title: String { switch self { case .http: "远程"; case .file: "本地"; case .inline: "内联" } }
}
