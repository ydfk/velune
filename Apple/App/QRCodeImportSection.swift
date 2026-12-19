import SwiftUI
import AVFoundation
import Vision

struct QRCodeImportSection: View {
    @Bindable var controller: QRCodeImportController
    @State private var scanning = false
    let onPick: () -> Void
    let onUse: (String) -> Void
    let onUseNodes: (String) -> Void

    var body: some View {
        Section {
            Button("扫码", systemImage: "qrcode.viewfinder") {
                controller.close()
                scanning = true
            }
            .accessibilityIdentifier("qr-import-camera")
            .sheet(isPresented: $scanning) {
                QRScanner { payload in
                    scanning = false
                    if let url = payload.subscriptionURL { onUse(url.absoluteString) }
                    else if payload.containsNodeLinks { onUseNodes(payload.text) }
                }
            }
            Button("读取二维码图片", systemImage: "photo", action: onPick)
                .disabled(controller.reading).accessibilityIdentifier("qr-import-pick")
            if controller.reading {
                ProgressView("正在识别图片…")
                Button("取消识别") { controller.close() }.accessibilityIdentifier("qr-import-cancel")
            }
            if let failure = controller.failure {
                Text(failure).foregroundStyle(.secondary).accessibilityIdentifier("qr-import-error")
            }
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
                    } else if payload.containsNodeLinks {
                        VStack(alignment: .leading, spacing: 12) {
                            Text("节点链接（待检查）")
                            DisclosureGroup {
                                Text(payload.text).font(.body.monospaced()).textSelection(.enabled)
                                    .accessibilityIdentifier("qr-import-payload-" + payload.id)
                            } label: { Text("查看完整节点链接").frame(minHeight: 44, alignment: .leading) }
                            Button { onUseNodes(payload.text) } label: {
                                Text("使用这些节点链接").frame(minHeight: 44, alignment: .leading)
                            }.buttonStyle(.borderless).accessibilityIdentifier("qr-import-use-nodes-" + payload.id)
                        }.padding(.vertical, 4)
                    } else {
                        Text("此内容无法用作订阅地址或节点链接。请选择支持的二维码，或使用 YAML 导入。")
                            .foregroundStyle(.secondary).accessibilityIdentifier("qr-import-unsupported")
                    }
                }
                Button("清除识别结果") { controller.close() }.accessibilityIdentifier("qr-import-clear")
            } header: { Text("识别结果") } footer: {
                Text("完整内容可能含访问令牌或节点密码。不会自动打开网址、转换或执行其他操作。")
            }
        }
    }
}


private struct QRScanner: View {
    let onRead: (QRCodePayload) -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @State private var camera = QRVideoCapture()
    @State private var message: String?
    @State private var active = false

    var body: some View {
        VStack(spacing: 16) {
            HStack {
                Text("扫描二维码").font(.headline)
                Spacer()
                Button("取消") { active = false; dismiss() }
            }
            CameraPreview(session: camera.session)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(.black).clipShape(RoundedRectangle(cornerRadius: 18))
            Text(message ?? "对准一个订阅或节点二维码。仅填入草稿，不会自动访问地址。")
                .foregroundStyle(.secondary).multilineTextAlignment(.center)
        }
        .padding()
        #if os(macOS)
        .frame(width: 480, height: 430)
        #endif
        .task {
            active = true
            let granted = await AVCaptureDevice.requestAccess(for: .video)
            guard !Task.isCancelled, active else { return }
            guard granted else {
                message = "相机权限未开启。可在系统设置中允许相机访问，或返回选择二维码图片。"
                return
            }
            camera.start { value in
                guard active else { return }
                guard let value else {
                    message = "相机不可用，请返回选择二维码图片或粘贴地址。"
                    return
                }
                guard let payload = try? QRCodePayload(text: value),
                      payload.subscriptionURL != nil || payload.containsNodeLinks else {
                    message = "未识别到订阅或节点链接，请换一个二维码。"
                    return
                }
                active = false
                onRead(payload)
            }
        }
        .onChange(of: phase) { _, phase in
            if phase == .background { active = false; camera.stop(); dismiss() }
        }
        .onDisappear { active = false; camera.stop() }
    }
}

// 会话配置、取帧和回调状态仅在同一串行队列访问。预览层由主线程持有，不保存图像。
private final class QRVideoCapture: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    let session = AVCaptureSession()
    private let queue = DispatchQueue(label: "dev.velune.qr.capture")
    private var receive: (@MainActor @Sendable (String?) -> Void)?
    private var nextFrame = 0.0

    func start(_ receive: @escaping @MainActor @Sendable (String?) -> Void) {
        queue.async { [self] in
            let output = AVCaptureVideoDataOutput()
            guard let camera = AVCaptureDevice.default(for: .video),
                  let input = try? AVCaptureDeviceInput(device: camera), session.canAddInput(input) else {
                Task { @MainActor in receive(nil) }
                return
            }
            session.addInput(input)
            guard session.canAddOutput(output) else {
                Task { @MainActor in receive(nil) }
                return
            }
            output.alwaysDiscardsLateVideoFrames = true
            output.setSampleBufferDelegate(self, queue: queue)
            session.addOutput(output)
            self.receive = receive
            session.startRunning()
            if !session.isRunning { Task { @MainActor in receive(nil) } }
        }
    }

    func stop() {
        queue.async { [self] in
            receive = nil
            session.stopRunning()
        }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        let now = ProcessInfo.processInfo.systemUptime
        guard let receive, now >= nextFrame else { return }
        nextFrame = now + 0.25
        let request = VNDetectBarcodesRequest()
        request.symbologies = [.qr]
        do {
            try VNImageRequestHandler(cmSampleBuffer: sampleBuffer, options: [:]).perform([request])
            guard let results = request.results, results.count == 1, let text = results.first?.payloadStringValue else { return }
            Task { @MainActor in receive(text) }
        } catch {
            self.receive = nil
            Task { @MainActor in receive(nil) }
        }
    }
}

#if os(iOS)
private struct CameraPreview: UIViewRepresentable {
    let session: AVCaptureSession
    final class PreviewView: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
    }
    func makeUIView(context: Context) -> PreviewView {
        let view = PreviewView()
        let preview = view.layer as? AVCaptureVideoPreviewLayer
        preview?.session = session
        preview?.videoGravity = .resizeAspectFill
        return view
    }
    func updateUIView(_ view: PreviewView, context: Context) {}
}
#elseif os(macOS)
private struct CameraPreview: NSViewRepresentable {
    let session: AVCaptureSession
    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        let preview = AVCaptureVideoPreviewLayer(session: session)
        preview.videoGravity = .resizeAspectFill
        view.layer = preview
        view.wantsLayer = true
        return view
    }
    func updateNSView(_ view: NSView, context: Context) {}
}
#endif
