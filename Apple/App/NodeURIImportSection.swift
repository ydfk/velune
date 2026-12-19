import SwiftUI

struct NodeURIImportSection: View {
    @Bindable var controller: NodeURIImportController
    let importing: Bool
    let onPreview: () -> Void
    @State private var page = 0
    private let pageSize = 20

    var body: some View {
        Section {
            Text("每行一条节点链接，也可粘贴 Base64 列表。先预览检查，再明确导入为本地配置。")
                .foregroundStyle(.secondary)
            Button("预览节点", systemImage: "list.bullet.rectangle") { page = 0; onPreview() }
                .disabled(controller.input.isEmpty || controller.converting || importing)
                .accessibilityIdentifier("node-uri-preview")
            if controller.converting {
                ProgressView("正在检查节点…")
                Button("取消检查") { controller.cancel() }.accessibilityIdentifier("node-uri-cancel")
            }
            if let failure = controller.failure {
                Text(failure).foregroundStyle(.secondary).accessibilityIdentifier("node-uri-error")
            }
        } header: { Text("检查节点链接") } footer: {
            Text("本机转换不会下载订阅、测速或连接。编辑输入、切换方式或进入后台后需要重新预览。")
        }.onChange(of: controller.snapshot?.sourceSHA256) { _, _ in page = 0 }
        if let snapshot = controller.snapshot {
            Section {
                Text("已检查 \(snapshot.nodes.count) 个节点").accessibilityIdentifier("node-uri-count")
                let insecure = snapshot.nodes.filter(\.skipsCertificateVerification).count
                if insecure > 0 {
                    Text("有 \(insecure) 个节点设置跳过证书验证").foregroundStyle(.secondary)
                        .accessibilityIdentifier("node-uri-insecure-count")
                }
                ForEach(Array(snapshot.nodes.enumerated().dropFirst(page * pageSize).prefix(pageSize)), id: \.offset) { _, node in
                    VStack(alignment: .leading, spacing: 6) {
                        Text(node.name)
                        Text(node.type.uppercased()).foregroundStyle(.secondary)
                        if node.skipsCertificateVerification {
                            Label("已设置跳过证书验证", systemImage: "exclamationmark.triangle")
                                .foregroundStyle(.secondary).accessibilityIdentifier("node-uri-insecure")
                        }
                    }.padding(.vertical, 4)
                }
                if snapshot.nodes.count > pageSize {
                    Text("显示第 \(page * pageSize + 1)–\(min((page + 1) * pageSize, snapshot.nodes.count)) 个节点")
                        .foregroundStyle(.secondary).accessibilityIdentifier("node-uri-page")
                    HStack {
                        Button("上一页节点") { page = max(0, page - 1) }.disabled(page == 0)
                        Spacer()
                        Button("下一页节点") { page += 1 }.disabled((page + 1) * pageSize >= snapshot.nodes.count)
                    }.buttonStyle(.borderless).frame(minHeight: 44)
                }
                DisclosureGroup {
                    GeneratedYAMLPreview(data: snapshot.yaml)
                } label: { Text("查看生成的完整 YAML").frame(minHeight: 44, alignment: .leading) }
                Text("点击“导入”保存这份本地配置，名称可留空。").foregroundStyle(.secondary)
            } header: { Text("节点预览") } footer: {
                Text("YAML 含节点认证信息，请按需展开。默认使用第一个节点；导入不会直接改变正在运行的连接。")
            }
        }
    }
}
