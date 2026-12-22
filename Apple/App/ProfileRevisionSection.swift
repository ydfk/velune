import SwiftUI

struct ProfileRevisionSection: View {
    @Bindable var editor: ProfileRevisionController
    let current: ProfileRecord
    let externalBusy: Bool
    let onChanged: @MainActor () async -> Void
    @Binding var selection: TextSelection?
    let onLocate: @MainActor (Range<String.Index>) -> Void
    @State private var confirmReload = false
    @State private var showingSource = false
    @State private var showingOptions = false
    var editingText: FocusState<Bool>.Binding

    var body: some View {
        Section {
            if editor.loaded {
                if current.source == .subscription { submitButton }
                Button(showingSource ? "收起 YAML" : current.source == .local ? "查看与编辑 YAML" : "查看 YAML",
                       systemImage: "doc.text") {
                    editingText.wrappedValue = false
                    showingSource.toggle()
                }
                .accessibilityIdentifier("revision-open")
                .disabled(editor.busy)
                if showingSource {
                    if current.source == .local {
                        TextEditor(text: $editor.draft, selection: $selection)
                            .font(.system(.body, design: .monospaced)).frame(height: 280).id("revision-editor")
                            .autocorrectionDisabled().focused(editingText).accessibilityIdentifier("revision-yaml")
                            .disabled(editor.busy || externalBusy)
                            #if os(iOS)
                            .textInputAutocapitalization(.never)
                            #endif
                        submitButton
                    } else {
                        Text(editor.draft).font(.system(.footnote, design: .monospaced)).textSelection(.enabled)
                            .accessibilityIdentifier("revision-source")
                    }
                }
            }
            if editor.busy {
                ProgressView(editor.cancelling ? "正在取消" : "正在读取、检查或保存")
                    .accessibilityIdentifier("revision-progress")
                Button("取消操作") { editor.cancel() }
                    .accessibilityIdentifier("revision-cancel").disabled(editor.cancelling)
            }
            if let failure = editor.failure {
                Text(failure).foregroundStyle(.secondary).textSelection(.enabled).accessibilityIdentifier("revision-error")
            }
            if let issue = editor.validationIssue, let position = issue.position {
                Button("定位到第 \(position.line) 行") {
                    showingSource = true
                    if let range = issue.sourceRange(in: editor.draft) { onLocate(range) }
                }.accessibilityIdentifier("revision-locate").disabled(editor.busy || editor.stale || externalBusy)
            }
            if let notice = editor.notice {
                Text(notice).foregroundStyle(.secondary).accessibilityIdentifier("revision-notice")
            }
            if current.source == .subscription || showingSource || editor.needsRecheck || editor.stale || editor.failure != nil {
                DisclosureGroup("高级选项", isExpanded: $showingOptions) {
                    if editor.loaded {
                        Toggle(current.source == .local ? "保存后再准备资源" : "更新后再准备资源", isOn: $editor.allowUnpreparedResources)
                            .accessibilityIdentifier("revision-defer-resources").disabled(editor.busy || editor.stale || externalBusy)
                        if current.source == .subscription {
                            Toggle("忽略缓存，重新下载", isOn: $editor.forceUpdate)
                                .accessibilityIdentifier("revision-force-update").disabled(editor.busy || editor.stale || externalBusy)
                        }
                    }
                    Button("重新读取原文") {
                        if editor.dirty { confirmReload = true }
                        else { reread() }
                    }.accessibilityIdentifier("revision-reload").disabled(editor.busy || externalBusy)
                }
            }
            if editor.allowUnpreparedResources {
                Text("仅保存原文，连接前需要补齐本地资源。")
                    .foregroundStyle(.secondary).accessibilityIdentifier("revision-defer-explanation")
            }
        }
        .onChange(of: editor.busy) { _, busy in if busy { editingText.wrappedValue = false; selection = nil } }
        .alert("放弃未保存的文本？", isPresented: $confirmReload) {
            Button("取消", role: .cancel) {}
            Button("重新读取", role: .destructive) { reread() }
        } message: { Text("请先复制需要保留的内容。重新读取会替换编辑区中的文本。") }
    }

    private var submitButton: some View {
        Button(current.source == .local ? "检查并保存" : "更新订阅",
               systemImage: current.source == .local ? "checkmark.circle" : "arrow.clockwise") {
            selection = nil
            Task {
                await ImportPreparation.$current.withValue(ImportPreparation()) {
                    if await editor.submit() { await onChanged() }
                }
            }
        }.accessibilityIdentifier("revision-submit").disabled(!editor.canSubmit || externalBusy)
    }

    private func reread() { selection = nil; Task { if await editor.reload(current) { await onChanged() } } }
}
