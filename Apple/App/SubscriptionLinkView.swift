import SwiftUI
#if os(iOS)
import UIKit
#else
import AppKit
#endif

struct SubscriptionLinkView: View {
    @Bindable var model: VeluneAppModel
    let profileID: UUID
    @State private var controller: SubscriptionLinkController
    @State private var revealed = false
    @State private var copyNotice: String?
    @Environment(\.scenePhase) private var scenePhase

    init(model: VeluneAppModel, profileID: UUID, provider: any SubscriptionLinkProviding) {
        self.model = model; self.profileID = profileID
        _controller = State(initialValue: SubscriptionLinkController(provider: provider))
    }
    private var current: ProfileRecord? { model.profiles.first { $0.id == profileID } }
    private var sourceKey: String { current.map { $0.id.uuidString + $0.revisionID.uuidString + $0.source.rawValue } ?? "removed" }

    var body: some View {
        Form {
            Section {
                #if DEBUG && targetEnvironment(simulator)
                if ProfileRevisionUITestSupport.enabled {
                    Text("合成订阅链接测试：钥匙串与二维码使用实际实现，订阅响应为合成内容，不建立系统隧道。").foregroundStyle(.secondary)
                }
                #endif
                Text("分享订阅地址，让接收设备自行下载配置。链接和二维码可能含访问令牌，请只交给可信任的接收方。").foregroundStyle(.secondary)
                Text("本页不刷新订阅，也不改变当前连接。").foregroundStyle(.secondary)
            }
            Section {
                if controller.loading { ProgressView("正在读取链接…") }
                if let snapshot = controller.snapshot {
                    LabeledContent("链接大小", value: snapshot.content.count.formatted(.byteCount(style: .file)))
                    if let readAt = controller.readAt { LabeledContent("读取时间", value: readAt.displayDateTime) }
                    Button(revealed ? "隐藏完整链接" : "显示完整链接") { revealed.toggle() }
                        .accessibilityIdentifier("subscription-link-reveal")
                    if revealed {
                        Text(snapshot.text).font(.body.monospaced()).textSelection(.enabled)
                            .accessibilityIdentifier("subscription-link-text")
                    }
                }
                Button("重新读取链接") { Task { clearPresentation(); await controller.reload() } }
                    .disabled(controller.loading || current?.source != .subscription)
                    .accessibilityIdentifier("subscription-link-reload")
            } header: { Text("订阅链接") } footer: {
                Text("复制、分享和二维码使用本次读取的完整地址；来源变化后请重新读取。")
            }
            if let failure = controller.failure?.message {
                Section { Text(failure).foregroundStyle(.secondary).accessibilityIdentifier("subscription-link-error") }
            }
            if let snapshot = controller.snapshot {
                Section {
                    Button("复制订阅链接", systemImage: "doc.on.doc") { copy(snapshot.text) }
                        .accessibilityIdentifier("subscription-link-copy")
                    ShareLink(item: SubscriptionLinkShareItem(snapshot: snapshot),
                              preview: SharePreview("订阅链接", image: Image(systemName: "link"))) {
                        Label("分享订阅链接", systemImage: "square.and.arrow.up")
                    }.accessibilityIdentifier("subscription-link-share")
                    if let copyNotice { Text(copyNotice).foregroundStyle(.secondary).accessibilityIdentifier("subscription-link-copy-notice") }
                } footer: {
                    Text("复制会写入系统剪贴板。打开分享面板不代表链接已送达。")
                }
                Section {
                    if controller.qrGenerating { ProgressView("正在生成二维码…") }
                    if let code = controller.qrCode {
                        if let image = qrImage(code) {
                            let modules = code.modules + 2 * SubscriptionQRCode.quietZone
                            let side = CGFloat(modules * max(1, 300 / modules))
                            image.resizable().interpolation(.none).frame(width: side, height: side)
                                .frame(maxWidth: .infinity)
                                .accessibilityLabel("包含完整订阅地址的二维码").accessibilityIdentifier("subscription-link-qr")
                        } else {
                            Text("二维码图片无法显示，请复制完整链接。").foregroundStyle(.secondary)
                        }
                        ShareLink(item: SubscriptionQRShareItem(code: code),
                                  preview: SharePreview("订阅二维码", image: Image(systemName: "qrcode"))) {
                            Label("分享二维码图片", systemImage: "square.and.arrow.up")
                        }.accessibilityIdentifier("subscription-link-qr-share")
                        Button("隐藏二维码") { controller.hideQRCode() }.accessibilityIdentifier("subscription-link-qr-hide")
                    } else {
                        Button("显示二维码", systemImage: "qrcode") { Task { await controller.showQRCode() } }
                            .disabled(controller.qrGenerating).accessibilityIdentifier("subscription-link-qr-show")
                    }
                    if let failure = controller.qrFailure {
                        Text(failure).foregroundStyle(.secondary).accessibilityIdentifier("subscription-link-qr-error")
                    }
                } header: { Text("二维码") } footer: {
                    Text("在本机生成，包含完整链接。长链接可能无法编码，此时可复制或分享文本。")
                }
            }
        }.formStyle(.grouped).navigationTitle("订阅链接与二维码")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .task(id: sourceKey + (scenePhase == .background ? "-background" : "-foreground")) {
            clearPresentation()
            if scenePhase == .background { controller.close() }
            else { await controller.bind(current) }
        }
        .onDisappear { clearPresentation(); controller.close() }
    }
    private func clearPresentation() { revealed = false; copyNotice = nil }
    private func copy(_ text: String) {
        #if os(iOS)
        UIPasteboard.general.string = text; copyNotice = "已复制订阅链接。"
        #else
        NSPasteboard.general.clearContents()
        copyNotice = NSPasteboard.general.setString(text, forType: .string) ? "已复制订阅链接。" : "未能写入剪贴板，请重试。"
        #endif
    }
    private func qrImage(_ code: SubscriptionQRCode) -> Image? {
        #if os(iOS)
        UIImage(data: code.png).map { Image(uiImage: $0) }
        #else
        NSImage(data: code.png).map { Image(nsImage: $0) }
        #endif
    }
}
