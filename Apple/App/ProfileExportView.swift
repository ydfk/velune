import SwiftUI

struct ProfileExportView: View {
    @Bindable var model: VeluneAppModel
    let profileID: UUID
    @State private var controller: ProfileExportController
    @State private var exporting = false
    @State private var document = ProfileYAMLDocument()
    @State private var exportName = "Velune.yaml"
    @State private var exportContext: String?
    @State private var savedName: String?
    @State private var fileFailure: String?
    @Environment(\.scenePhase) private var scenePhase

    init(model: VeluneAppModel, profileID: UUID, provider: any ProfileYAMLExportProviding) {
        self.model = model; self.profileID = profileID
        _controller = State(initialValue: ProfileExportController(provider: provider))
    }
    private var current: ProfileRecord? { model.profiles.first { $0.id == profileID } }
    private var sourceKey: String {
        current.map { $0.id.uuidString + $0.revisionID.uuidString + $0.source.rawValue } ?? "removed"
    }
    var body: some View {
        Form {
            Section {
                #if DEBUG && targetEnvironment(simulator)
                if ProcessInfo.processInfo.environment["VELUNE_UI_TEST_YAML_EXPORT"] == "1",
                   UUID(uuidString: ProcessInfo.processInfo.environment["VELUNE_UI_TEST_ROOT"] ?? "") != nil {
                    Text("合成原文导出测试：使用真实资料库，资料库不访问真实订阅或 CloudKit。文件与分享由系统面板处理，不建立系统隧道。").foregroundStyle(.secondary)
                }
                #endif
                Text("导出保存的 YAML 原文，不刷新订阅，也不打包外部资源文件。接收设备仍需导入并准备资源。")
                    .foregroundStyle(.secondary)
                Text("原文可能包含节点密码和资源地址。需要加密副本时，请使用设置中的“备份与恢复”。")
                    .foregroundStyle(.secondary)
            }
            Section {
                if controller.loading { ProgressView("正在读取原文…") }
                if let snapshot = controller.snapshot {
                    LabeledContent("文件名", value: snapshot.filename).accessibilityIdentifier("profile-export-filename")
                    LabeledContent("原文大小", value: snapshot.content.count.formatted(.byteCount(style: .file)))
                    if let readAt = controller.readAt { LabeledContent("读取时间", value: readAt.displayDateTime) }
                    Text("SHA-256").font(.caption).foregroundStyle(.secondary)
                    Text(snapshot.digest).font(.body.monospaced()).textSelection(.enabled)
                        .accessibilityIdentifier("profile-export-digest")
                }
                Button("重新读取原文") {
                    Task { savedName = nil; fileFailure = nil; await controller.reload() }
                }.disabled(controller.loading || current == nil)
                    .accessibilityIdentifier("profile-export-reload")
            } header: { Text("原文快照") } footer: {
                Text("保存和分享都使用读取时的原文字节；本页不包含未保存的编辑草稿。")
            }
            if let failure = controller.failure?.message ?? fileFailure {
                Section { Text(failure).foregroundStyle(.secondary).accessibilityIdentifier("profile-export-error") }
            }
            if let snapshot = controller.snapshot {
                Section {
                    Button("保存 YAML 文件", systemImage: "square.and.arrow.down") {
                        document = ProfileYAMLDocument(content: snapshot.content); exportName = snapshot.filename
                        exportContext = sourceKey; savedName = nil; fileFailure = nil; exporting = true
                    }.accessibilityIdentifier("profile-export-save")
                    ShareLink(item: YAMLShareItem(snapshot: snapshot),
                              preview: SharePreview(snapshot.filename, image: Image(systemName: "doc.text"))) {
                        Label("分享 YAML 文件", systemImage: "square.and.arrow.up")
                    }.accessibilityIdentifier("profile-export-share")
                } header: { Text("导出原文") } footer: {
                    Text("通过系统面板选择位置或接收方。打开分享面板不代表内容已送达。")
                }
            }
            if let savedName {
                Section { Text("已保存：\(savedName)").accessibilityIdentifier("profile-export-saved") }
            }
        }.formStyle(.grouped).navigationTitle("导出与分享")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .task(id: sourceKey + (scenePhase == .background ? "-background" : "-foreground")) {
            if scenePhase == .background {
                controller.close(); if !exporting { document = ProfileYAMLDocument() }
            } else {
                savedName = nil; fileFailure = nil
                await controller.bind(current)
            }
        }
        .onDisappear { controller.close(); if !exporting { document = ProfileYAMLDocument() } }
        .fileExporter(isPresented: $exporting, document: document, contentTypes: [.profileYAML], defaultFilename: exportName) { result in
            if exportContext == sourceKey {
                switch result {
                case .success(let url): savedName = url.lastPathComponent
                case .failure(let error):
                    if (error as? CocoaError)?.code != .userCancelled { fileFailure = "文件未能保存，请重新选择位置后重试。" }
                }
            }
            clearExport()
        } onCancellation: { clearExport() }
    }
    private func clearExport() {
        document = ProfileYAMLDocument(); exportContext = nil
    }
}
