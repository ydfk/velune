import SwiftUI

struct GeneratedYAMLPreview: View {
    let data: Data
    @State private var offsets = [0]
    private var page: UTF8TextPage? { try? UTF8TextPage(data: data, offset: offsets.last ?? 0) }
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("完整 YAML 分段显示，每段可选择复制。").foregroundStyle(.secondary)
            if let page {
                Text(page.text).font(.body.monospaced()).textSelection(.enabled).accessibilityIdentifier("node-uri-yaml")
                Text("第 \(offsets.count) 段").foregroundStyle(.secondary)
                HStack {
                    Button("上一段") { if offsets.count > 1 { offsets.removeLast() } }.disabled(offsets.count <= 1)
                    Spacer()
                    Button("下一段") { if let next = page.nextOffset { offsets.append(next) } }.disabled(page.nextOffset == nil)
                }.buttonStyle(.borderless).frame(minHeight: 44)
            } else { Text("无法读取内容，请重新预览节点。").foregroundStyle(.secondary) }
        }.onChange(of: data) { _, _ in offsets = [0] }
    }
}
