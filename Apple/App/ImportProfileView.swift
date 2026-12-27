import SwiftUI
import UniformTypeIdentifiers

enum ImportEntry { case subscription, file, nodes }

struct ImportProfileView: View {
    @Bindable var model: VeluneAppModel
    @Environment(\.dismiss) private var dismiss
    @State private var method = 0
    @State private var textKind = 0
    @State private var name = ""
    @State private var source = ""
    @State private var yaml = ""
    @State private var autoUpdateMinutes = SubscriptionUpdatePolicy.defaultMinutes
    @State private var file: URL?
    @State private var importTask: Task<Void, Never>?
    @State private var choosingFile = false
    @State private var pickingImage = false
    @State private var qr = QRCodeImportController()
    @State private var nodeImport: NodeURIImportController?
    @State private var imageTask: Task<Void, Never>?
    @State private var previewTask: Task<Void, Never>?
    private enum Replacement { case subscription(String), nodes(String) }
    @State private var replacement: Replacement?
    @State private var confirmingReplacement = false
    @State private var visible = false
    @Environment(\.scenePhase) private var scenePhase
    private enum Field: Hashable { case name, source, yaml, nodes }
    @FocusState private var editingField: Field?
    #if DEBUG && targetEnvironment(simulator)
    @State private var fixtureDocument = QRFixtureDocument()
    @State private var exportingFixture = false
    @State private var fixtureNotice: String?
    #endif

    init(model: VeluneAppModel) {
        self.model = model
        _method = State(initialValue: model.importEntry == .subscription ? 0 : model.importEntry == .file ? 1 : 2)
        _textKind = State(initialValue: model.importEntry == .nodes ? 1 : 0)
    }

    var body: some View {
        NavigationStack {
            Form {
                #if DEBUG && targetEnvironment(simulator)
                if QRCodeImportUITestSupport.enabled {
                    Section {
                        Text("合成导入测试：使用实际系统文件面板、二维码识别与节点转换。订阅响应为合成内容，资料库与钥匙串使用实际实现；不访问真实订阅或 CloudKit，不建立系统隧道。").foregroundStyle(.secondary)
                    }
                }
                #endif
                Section {
                    Picker("导入方式", selection: $method) {
                        Text("订阅").tag(0)
                        Text("文件").tag(1)
                        Text("文本").tag(2)
                    }.pickerStyle(.segmented).accessibilityIdentifier("import-method")
                }
                inputSection
                if method == 2, textKind == 1, let nodeImport {
                    NodeURIImportSection(controller: nodeImport, importing: model.isBusy, onPreview: {
                        editingField = nil; previewTask?.cancel()
                        previewTask = Task { await nodeImport.convert() }
                    })
                }
                if method == 0 || (method == 2 && textKind == 1) {
                    QRCodeImportSection(controller: qr, onPick: {
                        editingField = nil; pickingImage = true; choosingFile = true
                    }, onUse: useQRCode, onUseNodes: useNodeQRCode)
                }
                #if DEBUG && targetEnvironment(simulator)
                if NodeURIImportUITestSupport.enabled {
                    NodeURIImportUITestFixtureView(onFill: {
                        editingField = nil; method = 2; textKind = 1; nodeImport?.input = NodeURIImportUITestSupport.largeInput
                    })
                }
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
            .formStyle(.grouped).accessibilityIdentifier("import-form")
            .disabled(model.isBusy)
            .navigationTitle("导入配置")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { importTask?.cancel(); model.errorMessage = nil; dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("导入") { beginImport() }.accessibilityIdentifier("import-confirm").disabled(!canImport || model.isBusy)
                }
            }
            .alert(model.importMissingAttachment ? "缺少本地资源" : (model.importResourceDownloadFailed ? "外部资源下载失败" : "导入未完成"), isPresented: Binding(
                get: { model.errorMessage != nil && importTask == nil },
                set: { if !$0 { model.errorMessage = nil } }
            )) {
                if model.importMissingAttachment || model.importResourceDownloadFailed {
                    Button("仅保存原文") { beginImport(deferred: true) }
                }
                Button("返回", role: .cancel) { model.errorMessage = nil }
            } message: {
                if model.importMissingAttachment {
                    Text("配置引用了本地文件。可以先保存原文，再到「配置资源」添加附件。补齐前无法连接。")
                } else if model.importResourceDownloadFailed {
                    Text((model.errorMessage ?? "") + "\n\n可以先保存订阅原文，连接网络或切换代理后再在配置详情中准备资源。")
                } else {
                    Text(model.errorMessage ?? "")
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
            .alert(replacingNodes ? "替换节点链接？" : "替换订阅地址？", isPresented: $confirmingReplacement) {
                Button("取消", role: .cancel) { replacement = nil }
                Button(replacingNodes ? "使用识别的节点链接" : "使用识别的地址") {
                    if let replacement { applyQRCode(replacement) }; replacement = nil
                }
            } message: {
                Text(replacingNodes
                     ? "当前节点链接草稿将被识别结果替换。此操作不会转换、导入或连接；已有 YAML 草稿仍保留。"
                     : "当前输入的订阅地址将被识别结果替换。此操作不会下载或导入配置。")
            }
            .onAppear {
                visible = true; model.importMissingAttachment = false; model.importResourceDownloadFailed = false
                if nodeImport == nil, let converter = model.nodeURIConverter { nodeImport = NodeURIImportController(converter: converter) }
            }
            .onDisappear { visible = false; importTask?.cancel(); clearQR(); deactivateNodes(); nodeImport?.close() }
            .onChange(of: method) { _, _ in clearQR(); deactivateNodes(); editingField = nil }
            .onChange(of: textKind) { _, _ in clearQR(); deactivateNodes(); editingField = nil }
            .onChange(of: scenePhase) { _, phase in if phase == .background { clearQR(); deactivateNodes() } }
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
        .overlay {
            if model.isBusy {
                Color.black.opacity(0.14).ignoresSafeArea()
                VStack(spacing: 14) {
                    ProgressView()
                    Text(model.preparationProgress?.title ?? "正在检查配置").font(.headline)
                    Text("自动获取所需规则和数据库，可随时取消").font(.footnote).foregroundStyle(.secondary)
                    Button("取消") { importTask?.cancel() }.buttonStyle(.bordered)
                }
                .padding(24)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 22))
                .accessibilityIdentifier("import-progress")
            }
        }
    }

    private var inputSection: some View {
        Section {
            switch method {
            case 0:
                #if os(iOS)
                TextField("HTTPS 订阅地址", text: $source)
                    .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled().focused($editingField, equals: .source)
                #else
                TextField("HTTPS 订阅地址", text: $source).autocorrectionDisabled().focused($editingField, equals: .source)
                #endif
                Picker("自动更新", selection: $autoUpdateMinutes) {
                    ForEach(SubscriptionUpdatePolicy.presetIntervals, id: \.minutes) { item in
                        Text(item.title).tag(item.minutes)
                    }
                }
                Text("地址保存在本机钥匙串中。").font(.footnote).foregroundStyle(.secondary)
            case 1:
                Button(file?.lastPathComponent ?? "选择 YAML 文件") { pickingImage = false; choosingFile = true }
            default:
                Picker("文本内容", selection: $textKind) {
                    Text("YAML 配置").tag(0)
                    Text("节点链接").tag(1)
                }.pickerStyle(.menu).accessibilityIdentifier("import-text-kind")
                if textKind == 1 {
                    if let nodeImport {
                        TextEditor(text: Binding(get: { nodeImport.input }, set: { nodeImport.input = $0 }))
                            .focused($editingField, equals: .nodes).accessibilityIdentifier("import-node-uris")
                            .autocorrectionDisabled().font(.body.monospaced()).frame(height: 280).disabled(model.isBusy)
                            #if os(iOS)
                            .textInputAutocapitalization(.never)
                            #endif
                    } else { Text("节点转换暂不可用，请关闭导入页面并重试。").foregroundStyle(.secondary) }
                } else {
                    TextEditor(text: $yaml).focused($editingField, equals: .yaml).accessibilityIdentifier("import-yaml")
                        .autocorrectionDisabled().font(.body.monospaced()).frame(height: 280)
                }
            }
            TextField("配置名称（选填）", text: $name)
                .accessibilityIdentifier("import-name").focused($editingField, equals: .name)
        }
    }

    private var replacingNodes: Bool { if case .some(.nodes(_)) = replacement { return true }; return false }
    private func clearQR() {
        imageTask?.cancel(); imageTask = nil; qr.close(); replacement = nil; confirmingReplacement = false
    }
    private func deactivateNodes() { previewTask?.cancel(); previewTask = nil; nodeImport?.deactivate() }
    private func useQRCode(_ value: String) {
        editingField = nil
        if !source.isEmpty, !source.utf8.elementsEqual(value.utf8) { replacement = .subscription(value); confirmingReplacement = true }
        else { applyQRCode(.subscription(value)) }
    }
    private func useNodeQRCode(_ value: String) {
        editingField = nil
        guard let nodeImport else { model.errorMessage = "节点转换暂不可用，请关闭导入页面并重试。"; return }
        if !nodeImport.input.isEmpty, !nodeImport.input.utf8.elementsEqual(value.utf8) { replacement = .nodes(value); confirmingReplacement = true }
        else { applyQRCode(.nodes(value)) }
    }
    private func applyQRCode(_ value: Replacement) {
        switch value {
        case .subscription(let text): method = 0; source = text
        case .nodes(let text): method = 2; textKind = 1; nodeImport?.input = text
        }
        clearQR()
    }

    private var canImport: Bool {
        if method == 1 { return file != nil }
        if method == 0 { return (try? SubscriptionAddress.parse(trimmedAddress)) != nil }
        return textKind == 1 ? nodeImport?.snapshot != nil : !yaml.isEmpty
    }

    private var trimmedAddress: String { source.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var resolvedName: String {
        let custom = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard custom.isEmpty, method != 1 else { return custom }
        let base = method == 0 ? "我的订阅" : (textKind == 1 ? "节点配置" : "本地配置")
        let names = Set(model.profiles.map(\.name))
        var candidate = base, number = 1
        while names.contains(candidate) { number += 1; candidate = "\(base) \(number)" }
        return candidate
    }

    private func beginImport(deferred: Bool = false) {
        guard importTask == nil else { return }
        editingField = nil
        importTask = Task {
            defer { importTask = nil }
            await importProfile(allowDeferred: deferred)
        }
    }

    private func importProfile(allowDeferred: Bool) async {
        // 在首个 await 前固定实际提交内容，等待期间切换草稿不改变本次输入。
        let selectedMethod = method, selectedTextKind = textKind, importName = resolvedName, address = trimmedAddress, selectedFile = file, chosenIntervalMinutes = autoUpdateMinutes
        let content: Data
        if selectedMethod == 2 && selectedTextKind == 1 {
            guard let nodeImport, let snapshot = nodeImport.snapshot else { model.errorMessage = "请先重新预览节点。"; return }
            do { try snapshot.validate(source: Data(nodeImport.input.utf8)) }
            catch { model.errorMessage = "输入已变化，请重新预览节点后导入。"; return }
            content = snapshot.yaml
        } else { content = selectedMethod == 2 ? Data(yaml.utf8) : Data() }
        let success = await model.performImport(deferred: allowDeferred) { library in
            let profile: ProfileRecord
            switch selectedMethod {
            case 0:
                let url = try SubscriptionAddress.parse(address)
                profile = try await library.addSubscription(
                    name: importName,
                    url: url,
                    allowUnpreparedResources: allowDeferred,
                    fallbackToDeferredOnResourceError: !allowDeferred
                )
                var policy = model.subscriptionPolicy(for: profile.id)
                if chosenIntervalMinutes != SubscriptionUpdatePolicy.defaultMinutes {
                    policy = policy.applyingManualInterval(chosenIntervalMinutes)
                } else {
                    policy.intervalMinutes = chosenIntervalMinutes
                }
                await model.updateSubscriptionPolicy(policy, for: profile.id)
            case 1:
                guard let selectedFile else { throw ProfileLibraryError.fileUnavailable }
                profile = try await library.importFile(selectedFile, name: importName.isEmpty ? nil : importName, allowUnpreparedResources: allowDeferred)
            default:
                profile = try await library.importLocal(name: importName, content: content,
                    allowUnpreparedResources: selectedTextKind == 1 ? false : allowDeferred)
            }
            return profile
        }
        if success { dismiss() }
    }
}
