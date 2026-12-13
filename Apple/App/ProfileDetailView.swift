import SwiftUI

struct ProfileDetailView: View {
    @Bindable var model: VeluneAppModel
    let profile: ProfileRecord
    @State private var name = ""
    @FocusState private var editingText: Bool
    @State private var editor: ProfileRevisionController?
    @State private var selection: TextSelection?
    @Environment(\.scenePhase) private var scenePhase
    private var current: ProfileRecord { model.profiles.first(where: { $0.id == profile.id }) ?? profile }
    private var sourceKey: String {
        guard let value = model.profiles.first(where: { $0.id == profile.id }) else { return "removed" }
        return value.revisionID.uuidString + value.source.rawValue
    }
    var body: some View {
        ScrollViewReader { scroll in
        Form {
            #if DEBUG && targetEnvironment(simulator)
            if ProfileRevisionUITestSupport.enabled {
                Section {
                    Text("合成配置编辑测试，不建立系统隧道。订阅响应为合成内容，原文与资源由实际服务处理。").foregroundStyle(.secondary)
                    if current.source == .local {
                        Button("测试：另一个本机编辑") {
                            Task { await model.perform { try await ProfileRevisionUITestSupport.changeSource(library: $0, id: profile.id) } }
                        }.accessibilityIdentifier("revision-fixture-source-change").disabled(editor?.busy == true)
                    }
                }
            }
            #endif
            Section("配置资料") {
                TextField("名称", text: $name)
                Button("保存名称") { Task { await model.perform { try await $0.rename(profile.id, to: name) } } }
                    .disabled(name == current.name || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                Button(model.selectedID == profile.id ? "已设为当前配置" : "设为当前配置") { Task { await model.select(profile.id) } }
                    .disabled(model.selectedID == profile.id)
                if current.source == .subscription {
                    Button("复制为本地配置") { Task { await model.perform { _ = try await $0.duplicateAsLocal(profile.id, name: name + " 副本") } } }
                }
            }.disabled(model.isBusy || editor?.busy == true)
            if let usage = current.usage {
                Section("订阅信息") {
                    if let used = usage.used { LabeledContent("已用流量", value: ByteCountFormatter.string(fromByteCount: Int64(clamping: used), countStyle: .binary)) }
                    if let total = usage.total { LabeledContent("总额度", value: ByteCountFormatter.string(fromByteCount: Int64(clamping: total), countStyle: .binary)) }
                    if let expiry = usage.expiresAt { LabeledContent("到期时间") { Text(expiry, style: .date) } }
                }
            }
            if let provider = model.resourceProvider {
                Section("资源准备") {
                    NavigationLink {
                        ProfileResourcesView(provider: provider, profile: current) { await model.resourcesUpdated(profile.id) }
                    } label: { Label("配置资源", systemImage: "shippingbox") }
                    .accessibilityIdentifier("profile-resources-link").disabled(editor?.busy == true)
                }
            }
            if let library = model.library {
                Section("导出") {
                    NavigationLink("导出与分享") {
                        ProfileExportView(model: model, profileID: profile.id, provider: library)
                    }.accessibilityIdentifier("profile-export-link").disabled(editor?.busy == true)
                    if current.source == .subscription {
                        NavigationLink("订阅链接与二维码") {
                            SubscriptionLinkView(model: model, profileID: profile.id, provider: library)
                        }.accessibilityIdentifier("subscription-link-navigation").disabled(editor?.busy == true)
                    }
                }
            }
            if let editor {
                ProfileRevisionSection(editor: editor, current: current, externalBusy: model.isBusy, onChanged: {
                    await model.profileRevisionChanged(profile.id)
                }, selection: $selection, onLocate: { range in
                    scroll.scrollTo("revision-editor", anchor: .top)
                    selection = TextSelection(range: range); editingText = true
                }, editingText: $editingText)
            }
        }
        .formStyle(.grouped).navigationTitle(current.name)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        .scrollDismissesKeyboard(.interactively)
        .toolbar {
            ToolbarItemGroup(placement: .keyboard) {
                if editingText {
                    Button("全选") {
                        if let editor { selection = TextSelection(range: editor.draft.startIndex..<editor.draft.endIndex) }
                    }.accessibilityIdentifier("revision-select-all")
                    Spacer()
                    Button("完成编辑") { editingText = false }.accessibilityIdentifier("revision-keyboard-done")
                }
            }
        }
        #endif
        .task(id: sourceKey) {
            guard let current = model.profiles.first(where: { $0.id == profile.id }) else { editor?.invalidateSource(removed: true); return }
            name = current.name
            if let editor { await editor.bind(current) }
            else if let library = model.library {
                let value = ProfileRevisionController(library: library); editor = value; await value.bind(current)
            }
        }
        .onDisappear { editor?.close() }
        .onChange(of: scenePhase) { _, phase in if phase == .background { editor?.cancel() } }
        }
    }
}
