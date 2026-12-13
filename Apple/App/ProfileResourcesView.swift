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
        self.preparation = provider; self.localProvider = provider as? any LocalResourceProviding
        self.profile = profile; self.ruleProvider = provider as? any PreparedRuleProviding; self.onPrepared = onPrepared; _controller = State(initialValue: ProfileResourceController(provider: provider))
    }
    var body: some View {
        Form {
            Section {
                Text("更新会按这份配置的来源重新准备资源，供下次连接使用；不会刷新订阅原文，也不会自动重启或替换正在运行的会话。")
                    .foregroundStyle(.secondary)
                #if DEBUG && targetEnvironment(simulator)
                if ResourceUITestSupport.enabled { Text("合成资源下载测试，使用实际编译与缓存，不访问公网或 iCloud，不建立系统隧道。").foregroundStyle(.secondary) }
                #endif
            }
            if let localProvider, controller.inventory?.entries.contains(where: { $0.descriptor.sourceType == .file }) == true {
                Section {
                    NavigationLink("本地资源附件") {
                        LocalResourceView(profile: profile, provider: localProvider, preparation: preparation, onChanged: onPrepared)
                    }.accessibilityIdentifier("local-resource-link")
                }
            }
            Section {
                if let inventory = controller.inventory {
                    LabeledContent("资源声明", value: inventory.entries.count.formatted()).accessibilityIdentifier("resource-count")
                    if let preparedAt = inventory.preparedAt {
                        LabeledContent("准备时间", value: preparedAt.formatted()).accessibilityIdentifier("resource-prepared-at")
                    } else { Text("此源版本尚未有经过核对的准备结果。").foregroundStyle(.secondary).accessibilityIdentifier("resource-not-prepared") }
                    if let read = controller.readAt { LabeledContent("读取时间", value: read.formatted()) }
                }
                Button(controller.inventory?.preparedAt == nil ? "准备资源" : "更新资源") {
                    Task { await controller.refreshResources(); if controller.updated { await onPrepared() } }
                }.disabled(controller.loading || controller.updating || controller.failure == .notFound || controller.failure == .sourceChanged)
                    .accessibilityIdentifier("resource-update")
                Button("重新读取记录") { Task { await controller.reload() } }.disabled(controller.loading || controller.updating)
                    .accessibilityIdentifier("resource-reload")
                if controller.loading { ProgressView("正在核对准备记录…") }
                if controller.updating {
                    ProgressView("正在下载并校验资源…")
                    Button("取消准备", role: .cancel) { controller.cancelUpdate() }.accessibilityIdentifier("resource-cancel")
                }
            } header: { Text("准备记录") } footer: { Text("一次准备所有依赖；只有完整下载、编译和校验通过后才发布新结果。内联内容无需独立下载文件。") }
            if let failure = controller.failure {
                Section {
                    Text(failure.message).foregroundStyle(.secondary).accessibilityIdentifier("resource-error")
                    if controller.inventory != nil { Text("下面保留上次读取的记录；本次操作尚未确认成功，可重新读取以确认准备结果。").foregroundStyle(.secondary) }
                }
            }
            if controller.updated { Section { Text("资源已准备，重新连接后才会使用新结果。").foregroundStyle(.secondary).accessibilityIdentifier("resource-updated") } }
            if let inventory = controller.inventory {
                if inventory.entries.isEmpty {
                    Section { ContentUnavailableView("未发现外部或内联资源", systemImage: "shippingbox", description: Text("准备时会继续检查外部规则中的数据库依赖。")) }
                } else {
                    Section("资源") {
                        ForEach(inventory.entries.filter { query.isEmpty || $0.descriptor.name.localizedCaseInsensitiveContains(query) }) { entry in
                            NavigationLink {
                                ProfileResourceDetailView(entry: entry, preparedAt: inventory.preparedAt, readAt: controller.readAt, provider: ruleProvider,
                                    binding: inventory.preparedRevisionID.map { PreparedRuleBinding(profileID: inventory.profileID, sourceRevisionID: inventory.sourceRevisionID, preparedRevisionID: $0) })
                            } label: {
                                VStack(alignment: .leading, spacing: 5) {
                                    Text(entry.descriptor.displayName)
                                    Text(entry.descriptor.kind.title + " · " + entry.descriptor.sourceType.title).font(.caption).foregroundStyle(.secondary)
                                    Text(entry.descriptor.kind == .geodata ? (entry.file == nil ? "数据库尚未准备" : "数据库已校验") : (entry.descriptor.preparedPayloadCount.map { "准备内容：\($0.formatted()) 条" } ?? "尚无准备内容计数")).font(.caption).foregroundStyle(.secondary)
                                }.padding(.vertical, 3)
                            }.accessibilityIdentifier("profile-resource-" + entry.id)
                        }
                    }
                    if !query.isEmpty && !inventory.entries.contains(where: { $0.descriptor.name.localizedCaseInsensitiveContains(query) }) {
                        Section { Text("没有匹配的资源名称。").foregroundStyle(.secondary) }
                    }
                }
            }
        }.formStyle(.grouped).navigationTitle("配置资源")
        .searchable(text: $query, prompt: "搜索资源名称")
        .task(id: profile.revisionID) { await controller.bind(profileID: profile.id, sourceRevisionID: profile.revisionID) }
        .onDisappear { controller.close() }
    }
}

extension ResourceDescriptor.Kind {
    var title: String { switch self { case .proxy: "节点资源"; case .rule: "规则资源"; case .geodata: "Geo 数据库" } }
}
extension ResourceDescriptor.Source {
    var title: String { switch self { case .http: "远程下载"; case .file: "本地附件"; case .inline: "配置内联" } }
}
