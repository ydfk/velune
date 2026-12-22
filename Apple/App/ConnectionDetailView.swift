import SwiftUI

struct ConnectionDetailView: View {
    @Bindable var controller: ConnectionController
    let item: CoreConnection
    let session: ProviderReport
    @State private var confirmClose = false
    @State private var closed = false
    private var isCurrent: Bool { controller.session == session }
    var body: some View {
        Form {
            Section("目标") {
                LabeledContent("地址", value: item.destination.isEmpty ? "未提供" : item.destination).textSelection(.enabled)
                LabeledContent("网络", value: item.network.uppercased())
                LabeledContent("来源", value: item.source.isEmpty ? "未提供" : item.source).textSelection(.enabled)
                LabeledContent("开始时间", value: Date(timeIntervalSince1970: Double(item.startedAtMilliseconds) / 1000).displayDateTime)
            }
            Section("路由") {
                LabeledContent("命中规则", value: item.rule.isEmpty ? "未提供" : item.rule).accessibilityIdentifier("connection-rule")
                if !item.rulePayload.isEmpty { LabeledContent("规则内容", value: item.rulePayload).textSelection(.enabled) }
                LabeledContent("策略链", value: item.chains.isEmpty ? "未提供" : item.chains.reversed().joined(separator: " → "))
                    .accessibilityIdentifier("connection-chain")
            }
            Section {
                LabeledContent("上传", value: item.upload.formatted(.byteCount(style: .file)))
                LabeledContent("下载", value: item.download.formatted(.byteCount(style: .file)))
            } footer: { Text("此页显示打开时的记录。连接可能已结束；返回列表刷新查看最新状态。") }
            if item.truncated { Section { Text("部分字段因长度或不可显示字符已缩略。").foregroundStyle(.secondary) } }
            if !isCurrent { Section { Text("运行会话已变化，请返回刷新。").foregroundStyle(.secondary) } }
            if let failure = controller.failure { Section { Text(failure).foregroundStyle(.secondary) } }
            Section {
                if closed { Label("已断开此连接", systemImage: "checkmark.circle").accessibilityIdentifier("connection-closed") }
                else {
                    Button(role: .destructive) { confirmClose = true } label: {
                        if controller.mutating { ProgressView("正在断开…") } else { Text("断开此连接") }
                    }.disabled(!isCurrent || controller.mutating).accessibilityIdentifier("connection-close")
                }
            }
        }.formStyle(.grouped).navigationTitle("连接详情")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .alert("断开此连接？", isPresented: $confirmClose) {
            Button("断开此连接", role: .destructive) { Task { closed = await controller.close(item.id, expectedSession: session) } }
            Button("取消", role: .cancel) {}
        } message: { Text("应用可能立即重试连接，不会关闭系统隧道。") }
    }
}
