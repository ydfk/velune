import SwiftUI
import UniformTypeIdentifiers

struct ImportProfileView: View {
    @Bindable var model: VeluneAppModel
    @Environment(\.dismiss) private var dismiss
    @State private var method = 0
    @State private var allowUnpreparedResources = false
    @State private var name = ""
    @State private var source = ""
    @State private var yaml = ""
    @State private var file: URL?
    @State private var importTask: Task<Void, Never>?
    @State private var choosingFile = false
    @State private var pickingImage = false
    @State private var qr = QRCodeImportController()
    @State private var imageTask: Task<Void, Never>?
    @State private var replacement: String?
    @State private var confirmingReplacement = false
    @State private var visible = false
    @Environment(\.scenePhase) private var scenePhase
    private enum Field: Hashable { case name, source, yaml }
    @FocusState private var editingField: Field?
    #if DEBUG && targetEnvironment(simulator)
    @State private var fixtureDocument = QRFixtureDocument()
    @State private var exportingFixture = false
    @State private var fixtureNotice: String?
    #endif

    var body: some View {
        NavigationStack {
            Form {
                #if DEBUG && targetEnvironment(simulator)
                if QRCodeImportUITestSupport.enabled {
                    Section {
                        Text("合成图片导入测试：使用实际系统文件面板和二维码识别。订阅响应为合成内容，资料库与钥匙串使用实际实现；不访问真实订阅或 CloudKit，不建立系统隧道。").foregroundStyle(.secondary)
                    }
                }
                #endif
                Section {
                    Picker("导入方式", selection: $method) {
                        Text("订阅").tag(0)
                        Text("文件").tag(1)
                        Text("文本").tag(2)
                    }.pickerStyle(.segmented).accessibilityIdentifier("import-method")
                    TextField("配置名称", text: $name).accessibilityIdentifier("import-name").focused($editingField, equals: .name)
                }
                Section {
                    switch method {
                    case 0:
                        #if os(iOS)
                        TextField("HTTPS 订阅地址", text: $source)
                            .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled().focused($editingField, equals: .source)
                        #else
                        TextField("HTTPS 订阅地址", text: $source).autocorrectionDisabled().focused($editingField, equals: .source)
                        #endif
                        Text("地址保存在本机钥匙串中。").font(.footnote).foregroundStyle(.secondary)
                    case 1:
                        Button(file?.lastPathComponent ?? "选择 YAML 文件") { pickingImage = false; choosingFile = true }
                    default:
                        TextEditor(text: $yaml).focused($editingField, equals: .yaml).accessibilityIdentifier("import-yaml").autocorrectionDisabled().font(.system(.body, design: .monospaced)).frame(minHeight: 220)
                    }
                }
                if method == 0 {
                    QRCodeImportSection(controller: qr, onPick: {
                        editingField = nil; pickingImage = true; choosingFile = true
                    }, onUse: useQRCode)
                }
                Section {
                    Toggle("导入后再准备资源", isOn: $allowUnpreparedResources).accessibilityIdentifier("import-defer-resources")
                    if allowUnpreparedResources {
                        Text("只检查可离线核对的配置结构，保存原文后再到“配置资源”补齐附件并完整准备。此时不代表配置已可连接。").foregroundStyle(.secondary)
                    }
                }
                if let error = model.errorMessage { Section { Text(error).foregroundStyle(.secondary) } }
                if model.isBusy { ProgressView("正在检查配置") }
                #if DEBUG && targetEnvironment(simulator)
                if QRCodeImportUITestSupport.enabled {
                    QRCodeImportUITestFixtureView(libraryCount: model.profiles.count, notice: fixtureNotice, onExport: {
                        do {
                            fixtureNotice = nil; fixtureDocument = QRFixtureDocument(try QRCodeImportUITestSupport.png())
                            exportingFixture = true
                        } catch { fixtureNotice = "合成图片生成失败。" }
                    })
                }
                #endif
            }
            .formStyle(.grouped)
            .navigationTitle("导入配置")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { importTask?.cancel(); model.errorMessage = nil; dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("导入") { importTask = Task { await importProfile() } }.accessibilityIdentifier("import-confirm").disabled(!canImport || model.isBusy)
                }
            }
            .fileImporter(isPresented: $choosingFile, allowedContentTypes: pickingImage ? [.image] : [
                UTType(filenameExtension: "yaml") ?? .plainText,
                UTType(filenameExtension: "yml") ?? .plainText, .plainText
            ]) { result in
                guard visible else { return }
                switch result {
                case .success(let url):
                    if pickingImage { imageTask?.cancel(); imageTask = Task { await qr.read(url) } }
                    else { file = url }
                case .failure(let error):
                    if (error as? CocoaError)?.code != .userCancelled { model.errorMessage = "无法打开文件，请重新选择。" }
                }
            }
            #if DEBUG && targetEnvironment(simulator)
            .fileExporter(isPresented: $exportingFixture, document: fixtureDocument, contentTypes: [.png],
                          defaultFilename: QRCodeImportUITestSupport.filename) { result in
                if case .success(let url) = result { fixtureNotice = "合成图片已保存：" + url.lastPathComponent }
                else { fixtureNotice = "合成图片未保存。" }
                fixtureDocument = QRFixtureDocument()
            } onCancellation: { fixtureDocument = QRFixtureDocument() }
            #endif
            .alert("替换订阅地址？", isPresented: $confirmingReplacement) {
                Button("取消", role: .cancel) { replacement = nil }
                Button("使用识别的地址") { if let replacement { applyQRCode(replacement) }; replacement = nil }
            } message: {
                Text("当前输入的订阅地址将被识别结果替换。此操作不会下载或导入配置。")
            }
            .onAppear { visible = true }
            .onDisappear { visible = false; importTask?.cancel(); clearQR() }
            .onChange(of: method) { _, _ in clearQR() }
            .onChange(of: scenePhase) { _, phase in if phase == .background { clearQR() } }
            #if os(iOS)
            .toolbar {
                ToolbarItemGroup(placement: .keyboard) {
                    if editingField != nil {
                        Spacer()
                        Button("完成输入") { editingField = nil }.accessibilityIdentifier("import-keyboard-done")
                    }
                }
            }
            #endif
            .interactiveDismissDisabled(model.isBusy)
            #if os(macOS)
            .frame(minWidth: 480, minHeight: 420)
            #endif
        }
    }

    private func clearQR() {
        imageTask?.cancel(); imageTask = nil; qr.close(); replacement = nil; confirmingReplacement = false
    }
    private func useQRCode(_ value: String) {
        editingField = nil
        if !source.isEmpty, source != value { replacement = value; confirmingReplacement = true }
        else { applyQRCode(value) }
    }
    private func applyQRCode(_ value: String) {
        source = value; clearQR()
    }

    private var canImport: Bool {
        if method == 1 { return file != nil }
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        return method == 0 ? URL(string: source)?.host != nil : !yaml.isEmpty
    }

    private func importProfile() async {
        let success = await model.perform { library in
            let profile: ProfileRecord
            switch method {
            case 0:
                guard let url = URL(string: source) else { throw ProfileLibraryError.invalidSource }
                profile = try await library.addSubscription(name: name, url: url, allowUnpreparedResources: allowUnpreparedResources)
            case 1:
                guard let file else { throw ProfileLibraryError.fileUnavailable }
                profile = try await library.importFile(file, name: name.isEmpty ? nil : name, allowUnpreparedResources: allowUnpreparedResources)
            default:
                profile = try await library.importLocal(name: name, content: Data(yaml.utf8), allowUnpreparedResources: allowUnpreparedResources)
            }
            if try await library.selectedProfileID() == nil { try await library.select(profile.id) }
        }
        if success { dismiss() }
    }
}
