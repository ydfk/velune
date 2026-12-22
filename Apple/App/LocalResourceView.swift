import SwiftUI
import UniformTypeIdentifiers

struct LocalResourceView: View {
    let profile: ProfileRecord
    let onChanged: @MainActor () async -> Void
    @State private var controller: LocalResourceController
    @State private var choosingFile = false
    @State private var selection: LocalResourceSelection?
    @State private var confirmRemoval = false
    @State private var wasBackgrounded = false
    #if DEBUG && targetEnvironment(simulator)
    @State private var exportingFixture = false
    @State private var fixtureDocument = LocalResourceFixtureDocument(data: Data())
    @State private var fixtureFilename = ""
    @State private var fixtureResult: String?
    #endif
    @Environment(\.scenePhase) private var scenePhase

    init(profile: ProfileRecord, provider: any LocalResourceProviding, preparation: any ProfileResourceProviding,
         onChanged: @escaping @MainActor () async -> Void) {
        self.profile = profile; self.onChanged = onChanged
        #if DEBUG && targetEnvironment(simulator)
        _controller = State(initialValue: LocalResourceController(provider: provider, preparation: preparation, reader: { try await LocalResourceUITestSupport.read($0, maximum: $1) }))
        #else
        _controller = State(initialValue: LocalResourceController(provider: provider, preparation: preparation))
        #endif
    }
    var body: some View {
        Form {
            Section {
                Text("附件仅用于这台设备的此源版本，不随 iCloud 或备份携带。保存后仍需准备校验；新结果供下次连接使用，不改变当前会话。").foregroundStyle(.secondary)
                #if DEBUG && targetEnvironment(simulator)
                if LocalResourceUITestSupport.enabled { Text("合成本地文件测试，使用实际资料库、文件读取、编译与缓存，不建立系统隧道。").foregroundStyle(.secondary) }
                #endif
            }
            if let inventory = controller.inventory {
                Section {
                    LabeledContent("需要的文件路径", value: Set(inventory.requirements.map(\.relativePath)).count.formatted())
                    LabeledContent("尚缺文件路径", value: Set(inventory.missing.map(\.relativePath)).count.formatted()).accessibilityIdentifier("local-resource-missing")
                    if let preparedAt = inventory.preparedAt {
                        LabeledContent("核对的准备时间", value: preparedAt.displayDateTime).accessibilityIdentifier("local-resource-prepared-at")
                    } else { Text("此附件版本尚未有经过核对的准备结果。").foregroundStyle(.secondary).accessibilityIdentifier("local-resource-unprepared") }
                    if let readAt = controller.readAt { LabeledContent("读取时间", value: readAt.displayDateTime) }
                    if inventory.state.storedRevisionID != nil && inventory.state.matchingRevisionID == nil {
                        Text("旧源版本的附件不会自动用于当前配置，请重新选择文件。").foregroundStyle(.secondary)
                    }
                } header: { Text("本机输入") } footer: { Text("同一路径的多个声明共用一份输入，容量按其中最严格的声明限制。已保存字节不等于内容已通过内核校验。") }
            }
            if let failure = controller.failure {
                Section {
                    Text(failure).foregroundStyle(.secondary).accessibilityIdentifier("local-resource-error")
                    if controller.readAt != nil { Text("仍显示上次核对的记录；可重新读取确认操作结果。").foregroundStyle(.secondary) }
                }
            }
            if let notice = controller.notice { Section { Text(notice).foregroundStyle(.secondary).accessibilityIdentifier("local-resource-notice") } }
            if controller.busy {
                Section {
                    ProgressView("正在处理本地资源…")
                    Button("取消操作", role: .cancel) { controller.cancel() }.accessibilityIdentifier("local-resource-cancel")
                }
            }
            if controller.stale { Section { ContentUnavailableView("配置已变化", systemImage: "arrow.triangle.2.circlepath", description: Text("请返回配置详情，重新打开附件页面。")).frame(maxWidth: .infinity, alignment: .center) } }
            else if let inventory = controller.inventory {
                if inventory.requirements.isEmpty { Section { ContentUnavailableView("未声明本地资源", systemImage: "doc", description: Text("远程下载和内联内容不需要在此选择文件。")).frame(maxWidth: .infinity, alignment: .center) } }
                else {
                    Section {
                        Button("准备资源") { Task { if await controller.prepare() { await onChanged() } } }
                            .disabled(controller.busy || !inventory.missing.isEmpty).accessibilityIdentifier("local-resource-prepare")
                        Button("移除本机附件", role: .destructive) { confirmRemoval = true }
                            .disabled(controller.busy || inventory.state.matchingRevisionID == nil).accessibilityIdentifier("local-resource-remove")
                    }
                    ForEach(paths(inventory), id: \.relativePath) { requirement in
                        let samePath = inventory.requirements.filter { $0.relativePath == requirement.relativePath }
                        let file = inventory.state.files.first { saved in samePath.contains(where: { $0.id == saved.resourceID }) }
                        Section {
                            Text(requirement.relativePath).textSelection(.enabled)
                            Text(samePath.map(\.displayName).joined(separator: "、")).foregroundStyle(.secondary)
                            LabeledContent("文件上限", value: bytes(samePath.map(\.maximumSize).min() ?? requirement.maximumSize))
                            if let file { LabeledContent("保存的字节", value: bytes(file.byteCount)).accessibilityIdentifier("local-resource-file-" + requirement.id) }
                            else { Text("尚未选择文件").foregroundStyle(.secondary) }
                            Button(file == nil ? "选择文件" : "替换文件") {
                                selection = controller.selection(for: requirement)
                                choosingFile = selection != nil
                            }.disabled(controller.busy).accessibilityIdentifier("local-resource-choose-" + requirement.id)
                        } header: { Text(requirement.kind.title) }
                    }
                }
            }
            #if DEBUG && targetEnvironment(simulator)
            if LocalResourceUITestSupport.enabled { fixtureControls }
            #endif
        }.formStyle(.grouped).navigationTitle("本地资源附件")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar { Button("重新读取", systemImage: "arrow.clockwise") { Task { await controller.reload() } }
            .disabled(controller.busy || controller.stale).accessibilityIdentifier("local-resource-reload") }
        #if DEBUG && targetEnvironment(simulator)
        .fileExporter(isPresented: $exportingFixture, document: fixtureDocument, contentType: .plainText, defaultFilename: fixtureFilename) { result in
            switch result { case .success: fixtureResult = fixtureFilename; case .failure: fixtureResult = "合成文件未保存。" }
        }
        #endif
        .fileImporter(isPresented: $choosingFile, allowedContentTypes: [.data]) { result in
            guard let ticket = selection else { return }; selection = nil
            switch result {
            case .success(let url): Task { if await controller.selectFile(url, selection: ticket) { await onChanged() } }
            case .failure(let error): controller.pickerFailed(cancelled: (error as NSError).domain == NSCocoaErrorDomain && (error as NSError).code == NSUserCancelledError)
            }
        }
        .alert("移除本机附件？", isPresented: $confirmRemoval) {
            Button("取消", role: .cancel) {}
            Button("移除附件", role: .destructive) { Task { if await controller.remove() { await onChanged() } } }
        } message: { Text("只移除此源版本在本机保存的附件。下次连接需要重新选择并准备资源；原始配置和当前会话不变。") }
        .task(id: profile.revisionID) { await controller.bind(profileID: profile.id, sourceRevisionID: profile.revisionID) }
        .onDisappear { controller.close() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background { wasBackgrounded = true; controller.close() }
            else if phase == .active, wasBackgrounded, !choosingFile { wasBackgrounded = false; Task { await controller.reload() } }
        }
    }
    #if DEBUG && targetEnvironment(simulator)
    // 保存面板由页面持有，合成成功反馈不依赖 Form 内部行的虚拟化生命周期。
    private var fixtureControls: some View {
        Section("合成文件测试") {
            ForEach(["nodes", "rules", "replacement", "invalid"], id: \.self) { name in
                Button("导出测试文件 " + name) {
                    fixtureDocument = LocalResourceFixtureDocument(data: LocalResourceUITestSupport.data(name))
                    fixtureFilename = "Velune Local " + name + " " + UUID().uuidString
                    fixtureResult = nil; exportingFixture = true
                }.accessibilityIdentifier("local-fixture-export-" + name)
            }
            if let fixtureResult { Text(fixtureResult).foregroundStyle(.secondary).accessibilityIdentifier("local-fixture-export-result") }
        }
    }
    #endif
    private func paths(_ inventory: LocalResourceInventory) -> [LocalResourceRequirement] {
        var seen = Set<String>(); return inventory.requirements.filter { seen.insert($0.relativePath).inserted }
    }
    private func bytes(_ count: Int) -> String { ByteCountFormatter.string(fromByteCount: Int64(count), countStyle: .binary) }
}
