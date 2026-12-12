import SwiftUI

struct ProfileRevisionSection: View {
    @Bindable var editor: ProfileRevisionController
    let current: ProfileRecord
    let externalBusy: Bool
    let onChanged: @MainActor () async -> Void
    @Binding var selection: TextSelection?
    let onLocate: @MainActor (Range<String.Index>) -> Void
    @State private var confirmReload = false
    var editingText: FocusState<Bool>.Binding

    var body: some View {
        Section {
            if editor.loaded {
                if editor.record?.source == .local {
                    TextEditor(text: $editor.draft, selection: $selection)
                        .font(.system(.body, design: .monospaced)).frame(height: 280).id("revision-editor")
                        .autocorrectionDisabled().focused(editingText).accessibilityIdentifier("revision-yaml")
                        .disabled(editor.busy || externalBusy)
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        #endif
                }
                Toggle(current.source == .local ? "保存后再准备资源" : "更新后再准备资源", isOn: $editor.allowUnpreparedResources)
                    .accessibilityIdentifier("revision-defer-resources").disabled(editor.busy || editor.stale || externalBusy)
                if editor.allowUnpreparedResources {
                    Text("只检查可离线核对的结构。保存原文后仍需到“配置资源”补齐输入并完整准备，此时不代表配置已可连接。")
                        .foregroundStyle(.secondary).accessibilityIdentifier("revision-defer-explanation")
                }
                if current.source == .subscription {
                    Toggle("忽略缓存，重新下载", isOn: $editor.forceUpdate)
                        .accessibilityIdentifier("revision-force-update").disabled(editor.busy || editor.stale || externalBusy)
                }
                Button(current.source == .local ? "检查并保存" : "更新订阅") {
                    selection = nil
                    Task { if await editor.submit() { await onChanged() } }
                }.accessibilityIdentifier("revision-submit").disabled(!editor.canSubmit || externalBusy)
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
                    if let range = issue.sourceRange(in: editor.draft) { onLocate(range) }
                }.accessibilityIdentifier("revision-locate").disabled(editor.busy || editor.stale || externalBusy)
            }
            if let notice = editor.notice {
                Text(notice).foregroundStyle(.secondary).accessibilityIdentifier("revision-notice")
            }
            Button("重新读取原文") {
                if editor.dirty { confirmReload = true }
                else { reread() }
            }.accessibilityIdentifier("revision-reload").disabled(editor.busy || externalBusy)
        } header: {
            Text(current.source == .local ? "本地 YAML" : "订阅更新")
        } footer: {
            Text("保存或更新不切换当前连接。附件按源版本绑定，新原文需要重新核对资源。")
        }
        .onChange(of: editor.busy) { _, busy in if busy { editingText.wrappedValue = false; selection = nil } }
        .alert("放弃未保存的文本？", isPresented: $confirmReload) {
            Button("取消", role: .cancel) {}
            Button("重新读取", role: .destructive) { reread() }
        } message: { Text("请先复制需要保留的内容。重新读取会替换编辑区中的文本。") }
        if editor.record?.source == .subscription, editor.loaded {
            Section("原始 YAML") {
                Text(editor.draft).font(.system(.footnote, design: .monospaced)).textSelection(.enabled)
                    .accessibilityIdentifier("revision-source")
            }
        }
    }
    private func reread() { selection = nil; Task { if await editor.reload(current) { await onChanged() } } }
}
