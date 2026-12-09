import SwiftUI

struct UploadCollisionView: View {
    @Bindable var controller: SyncSettingsController
    let summary: UploadCollisionSummary
    @State private var preview: UploadCollisionPreview?
    @State private var reading = false
    @State private var confirming = false
    @State private var completed = false
    @State private var readID = UUID()
    var body: some View {
        Form {
            if controller.isSynthetic {
                Section { Label("本机同步流程测试，不访问 iCloud。", systemImage: "testtube.2").font(.footnote) }
            }
            Section {
                Text(summary.name).font(.headline)
                if completed {
                    Label("本机状态已保留", systemImage: "checkmark.circle")
                        .accessibilityIdentifier("upload-collision-completed")
                    Text("其他内容已另存为恢复副本，可在配置页查看。后续上传使用新的版本。")
                        .foregroundStyle(.secondary)
                } else {
                    Text("本机与收到的云端内容不同，这份配置的上传已暂停。")
                    Text("恢复会保留本机当前状态，将其他内容另存为恢复副本，再继续排队。不会重启连接。")
                        .foregroundStyle(.secondary)
                }
                if reading { ProgressView("正在读取…") }
                if let issue = controller.state.issue, issue != .conflict {
                    Text(SyncSettingsCopy.message(issue)).foregroundStyle(.secondary)
                }
                if preview == nil && !reading { Text("请重新读取资料后查看和恢复。").foregroundStyle(.secondary) }
            }
            if let preview {
                if !completed {
                    Section {
                        Button("保留本机状态并恢复") { confirming = true }
                            .accessibilityIdentifier("recover-upload-collision")
                            .disabled(controller.isBusy || reading)
                    } footer: {
                        Text("恢复副本保存为本地配置，不自动刷新订阅；双方加密记录仍保留。此操作不会立即连接。")
                    }
                }
                documentSection(preview.current, title: "本机当前状态")
                if preview.current != preview.frozen { documentSection(preview.frozen, title: "上传前的本机版本") }
                ForEach(Array(preview.remote.enumerated()), id: \.element.id) { index, branch in
                    documentSection(branch.document, title: preview.remote.count == 1 ? "收到的云端版本" : "收到的云端版本 \(index + 1)")
                }
            }
        }
        .formStyle(.grouped)
        .navigationTitle("上传冲突")
        .toolbar { Button("重新读取", systemImage: "arrow.clockwise") { Task { await reload() } }.disabled(controller.isBusy || completed) }
        .task { await reload() }
        .confirmationDialog("保留本机状态并恢复同步？", isPresented: $confirming, titleVisibility: .visible) {
            Button("保存副本并继续") {
                guard let token = preview?.token else { return }
                Task {
                    await controller.recoverUploadCollision(token)
                    completed = controller.state.phase == .enabled && !controller.state.collisions.contains { $0.id == summary.id }
                }
            }.accessibilityIdentifier("confirm-upload-collision")
        } message: { Text("本机当前编辑或删除意图保持不变。其他可恢复内容会另存副本，再用新的版本继续上传。") }
    }
    @ViewBuilder private func documentSection(_ document: LibrarySyncDocument?, title: String) -> some View {
        Section(title) {
            if let document {
                Text(document.name)
                LabeledContent("收藏与固定", value: "\(document.collection.favorites.count) / \(document.collection.pins.count)")
                DisclosureGroup("查看 YAML") {
                    Text(String(decoding: document.yaml.prefix(64 * 1024), as: UTF8.self))
                        .font(.system(.footnote, design: .monospaced)).textSelection(.enabled)
                    if document.yaml.count > 64 * 1024 { Text("此处显示前 64 KiB；恢复后可在配置详情查看完整内容。").font(.footnote).foregroundStyle(.secondary) }
                }
            } else { Text("已删除").foregroundStyle(.secondary) }
        }
    }
    private func reload() async {
        let id = UUID(); readID = id; reading = true
        defer { if readID == id { reading = false } }
        let result = await controller.previewUploadCollision(summary.id)
        guard readID == id, !Task.isCancelled else { return }
        preview = result
    }
}
