import SwiftUI
import UniformTypeIdentifiers

struct ImportProfileView: View {
    @Bindable var model: VeluneAppModel
    @Environment(\.dismiss) private var dismiss
    @State private var method = 0
    @State private var name = ""
    @State private var source = ""
    @State private var yaml = ""
    @State private var file: URL?
    @State private var importTask: Task<Void, Never>?
    @State private var choosingFile = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("导入方式", selection: $method) {
                        Text("订阅").tag(0)
                        Text("文件").tag(1)
                        Text("文本").tag(2)
                    }.pickerStyle(.segmented).accessibilityIdentifier("import-method")
                    TextField("配置名称", text: $name).accessibilityIdentifier("import-name")
                }
                Section {
                    switch method {
                    case 0:
                        #if os(iOS)
                        TextField("HTTPS 订阅地址", text: $source)
                            .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                        #else
                        TextField("HTTPS 订阅地址", text: $source).autocorrectionDisabled()
                        #endif
                        Text("地址保存在本机钥匙串中。").font(.footnote).foregroundStyle(.secondary)
                    case 1:
                        Button(file?.lastPathComponent ?? "选择 YAML 文件") { choosingFile = true }
                    default:
                        TextEditor(text: $yaml).accessibilityIdentifier("import-yaml").autocorrectionDisabled().font(.system(.body, design: .monospaced)).frame(minHeight: 220)
                    }
                }
                if let error = model.errorMessage { Section { Text(error).foregroundStyle(.secondary) } }
                if model.isBusy { ProgressView("正在检查配置") }
            }
            .formStyle(.grouped)
            .navigationTitle("导入配置")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { importTask?.cancel(); model.errorMessage = nil; dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("导入") { importTask = Task { await importProfile() } }.accessibilityIdentifier("import-confirm").disabled(!canImport || model.isBusy)
                }
            }
            .fileImporter(isPresented: $choosingFile, allowedContentTypes: [
                UTType(filenameExtension: "yaml") ?? .plainText,
                UTType(filenameExtension: "yml") ?? .plainText, .plainText
            ]) { result in
                switch result {
                case .success(let url): file = url
                case .failure: model.errorMessage = "无法打开文件，请重新选择。"
                }
            }
            .onDisappear { importTask?.cancel() }
            .interactiveDismissDisabled(model.isBusy)
            #if os(macOS)
            .frame(minWidth: 480, minHeight: 420)
            #endif
        }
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
                profile = try await library.addSubscription(name: name, url: url)
            case 1:
                guard let file else { throw ProfileLibraryError.fileUnavailable }
                profile = try await library.importFile(file, name: name.isEmpty ? nil : name)
            default:
                profile = try await library.importLocal(name: name, content: Data(yaml.utf8))
            }
            if try await library.selectedProfileID() == nil { try await library.select(profile.id) }
        }
        if success { dismiss() }
    }
}
