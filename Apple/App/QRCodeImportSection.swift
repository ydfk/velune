import SwiftUI

struct QRCodeImportSection: View {
    @Bindable var controller: QRCodeImportController
    let onPick: () -> Void
    let onUse: (String) -> Void

    var body: some View {
        Section {
            Button("读取二维码图片", systemImage: "qrcode.viewfinder", action: onPick)
                .disabled(controller.reading).accessibilityIdentifier("qr-import-pick")
            if controller.reading {
                ProgressView("正在识别图片…")
                Button("取消识别") { controller.close() }.accessibilityIdentifier("qr-import-cancel")
            }
            if let failure = controller.failure {
                Text(failure).foregroundStyle(.secondary).accessibilityIdentifier("qr-import-error")
            }
        } header: { Text("二维码图片") } footer: {
            Text("仅在本机识别。选择图片不会下载订阅，使用地址后仍需明确导入。")
        }
        if !controller.payloads.isEmpty {
            Section {
                Text("识别到 \(controller.payloads.count) 个不同内容，请核对后选择。").foregroundStyle(.secondary)
                    .accessibilityIdentifier("qr-import-count")
                ForEach(controller.payloads) { payload in
                    if let url = payload.subscriptionURL {
                        VStack(alignment: .leading, spacing: 12) {
                            Text(url.host ?? "订阅地址")
                            DisclosureGroup {
                                Text(payload.text).font(.body.monospaced()).textSelection(.enabled)
                                    .accessibilityIdentifier("qr-import-payload-" + payload.id)
                            } label: { Text("查看完整地址").frame(minHeight: 44, alignment: .leading) }
                            Button { onUse(url.absoluteString) } label: {
                                Text("使用这条订阅地址").frame(minHeight: 44, alignment: .leading)
                            }.buttonStyle(.borderless).accessibilityIdentifier("qr-import-use-" + payload.id)
                        }.padding(.vertical, 4)
                    } else {
                        Text("此内容无法用作订阅地址。请选择订阅二维码，或使用其他导入方式。")
                            .foregroundStyle(.secondary).accessibilityIdentifier("qr-import-unsupported")
                    }
                }
                Button("清除识别结果") { controller.close() }.accessibilityIdentifier("qr-import-clear")
            } header: { Text("识别结果") } footer: {
                Text("完整地址可能含访问令牌。不会自动打开二维码中的网址或其他操作。")
            }
        }
    }
}
