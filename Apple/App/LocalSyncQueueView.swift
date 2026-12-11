import SwiftUI

struct LocalSyncQueueView: View {
    @State private var controller: LocalSyncQueueController
    init(service: LocalSyncQueueService) { _controller = State(initialValue: LocalSyncQueueController(service: service)) }
    var body: some View {
        Form {
            Section {
                Text("查看这台设备保留的同步记录。各项可能指向同一份资料，不能相加为资料总数。")
                    .foregroundStyle(.secondary)
            }
            if controller.isBusy && controller.report == nil { Section { ProgressView("正在读取本机记录…") } }
            if controller.failure {
                Section { Text(controller.report == nil ? "本机同步记录暂无法读取，请刷新重试。" : "未能刷新，仍显示上次读取的结果。")
                    .foregroundStyle(.secondary).accessibilityIdentifier("queue-read-error") }
            }
            if let report = controller.report {
                Section("冻结占用") {
                    LabeledContent("已冻结版本") {
                        Text("\(report.frozen) / \(SyncOutboxStore.maximumRecords)").monospacedDigit().accessibilityIdentifier("queue-global-frozen")
                    }
                    LabeledContent("冻结数据", value: Int64(report.frozenBytes).formatted(.byteCount(style: .file)))
                    LabeledContent("读取时间", value: report.readAt.formatted(date: .omitted, time: .standard))
                }
                if !report.isComplete {
                    Section { Label("部分记录或归属信息无法完整读取，统计可能不完整。", systemImage: "exclamationmark.circle")
                        .foregroundStyle(.secondary).accessibilityIdentifier("queue-incomplete") }
                }
                if report.namespaces.isEmpty {
                    Section {
                        ContentUnavailableView(report.isComplete ? "还没有同步记录" : "传输记录暂不可用", systemImage: "tray",
                            description: Text(report.isComplete ? "加入同步空间后，这里会显示本机保留的版本和队列。" : "记录继续留在本机，可稍后刷新重试。"))
                            .accessibilityIdentifier("queue-empty")
                    }
                } else {
                    Section("同步空间") {
                        ForEach(report.namespaces) { space in
                            NavigationLink { LocalSyncQueueDetail(space: space, readAt: report.readAt) } label: {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text("空间 " + String(space.spaceID.uuidString.prefix(8)))
                                    Text(space.isCurrent ? "当前本机归属" : "历史空间").font(.caption).foregroundStyle(.secondary)
                                }.padding(.vertical, 3)
                            }.accessibilityIdentifier((space.isCurrent ? "queue-current-space-" : "queue-history-space-") + space.id)
                        }
                    }
                }
                Section {
                    Text("冻结版本、收到的历史和回执会继续保留。普通配置备份不包含这些同步历史；这里的统计不代表云端状态。")
                        .foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped).navigationTitle("本机同步记录")
        .toolbar { Button("刷新", systemImage: "arrow.clockwise") { Task { await controller.refresh() } }
            .disabled(controller.isBusy || controller.isStopping).accessibilityIdentifier("queue-refresh") }
        .task { await controller.refresh() }
        .onDisappear { Task { await controller.cancel() } }
    }
}

private struct LocalSyncQueueDetail: View {
    let space: LocalSyncQueueNamespace
    let readAt: Date
    var body: some View {
        Form {
            Section {
                LabeledContent("本机归属", value: space.isCurrent ? "当前" : "历史")
                LabeledContent("空间标识") { Text(space.spaceID.uuidString).font(.footnote.monospaced()).textSelection(.enabled) }
                LabeledContent("读取时间", value: readAt.formatted(date: .omitted, time: .standard))
            }
            if let library = space.library {
                Section {
                    count("关联资料", library.memberships, id: "queue-memberships")
                    count("未冻结的本机修改", library.laterChanges, id: "queue-later-changes")
                    if library.laterDeletions > 0 { count("其中待记录的删除", library.laterDeletions, id: "queue-later-deletions") }
                    count("冻结版本", library.frozen, id: "queue-frozen")
                    if library.confirmed > 0 { count("已确认待收尾", library.confirmed, id: "queue-confirmed") }
                    if library.retired > 0 { count("已退休待收尾", library.retired, id: "queue-retired") }
                    if library.orphanedExports > 0 { Label("部分冻结版本缺少资料归属，仍保留在本机。", systemImage: "exclamationmark.circle").foregroundStyle(.secondary) }
                } header: { Text("资料库") } footer: {
                    Text("冻结版本是为上传保留的加密副本。未冻结的修改另行记录，不会覆盖旧副本。")
                        .accessibilityIdentifier("queue-freeze-explanation")
                }
            }
            Section {
                if let transport = space.transport {
                    if let counts = transport.counts {
                        count("待上传记录", counts.queued, id: "queue-queued")
                        count("收到的版本", counts.received, id: "queue-received")
                        count("上传回执", counts.receipts, id: "queue-receipts")
                        count("被阻塞版本", counts.blocked, id: "queue-blocked")
                        LabeledContent("密文记录大小", value: Int64(counts.payloadBytes).formatted(.byteCount(style: .file)))
                    } else { Text("本机传输库暂无法读取，原有记录继续保留。").foregroundStyle(.secondary) }
                } else { Text("尚无可对应的本机传输库。").foregroundStyle(.secondary) }
            } header: { Text("传输记录") } footer: { Text("收到的版本包含已处理历史。盘点不验证原空间密钥，也不会发送、应用或清理记录。") }
        }.formStyle(.grouped).navigationTitle("空间记录")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
    }
    private func count(_ title: String, _ value: Int, id: String) -> some View {
        LabeledContent(title) { Text(value, format: .number).monospacedDigit().accessibilityIdentifier(id) }
    }
}
