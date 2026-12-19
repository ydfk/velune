#if DEBUG && targetEnvironment(simulator)
import CoreImage
import CoreImage.CIFilterBuiltins
import ImageIO
import Observation
import SwiftUI
import UniformTypeIdentifiers

enum QRCodeImportUITestSupport {
    static var enabled: Bool {
        ProcessInfo.processInfo.environment["VELUNE_UI_TEST_QR_IMPORT"] == "1" &&
            UUID(uuidString: ProcessInfo.processInfo.environment["VELUNE_UI_TEST_ROOT"] ?? "") != nil
    }
    static let address = "https://example.invalid/qr?token=synthetic%2Bimage"
    static var kind: String { ProcessInfo.processInfo.environment["VELUNE_UI_TEST_QR_KIND"] ?? "valid" }
    static var filename: String { "Velune QR " + (ProcessInfo.processInfo.environment["VELUNE_UI_TEST_ROOT"] ?? "") + "-" + kind + ".png" }
    static func png() throws -> Data {
        if kind == "valid" {
            let record = ProfileRecord(id: UUID(), name: "合成图片", source: .subscription, revisionID: UUID(), updatedAt: Date(), order: 0, usage: nil)
            return try SubscriptionQRCode.generate(SubscriptionLinkSnapshot(record: record, source: URL(string: address)!)).png
        }
        let picture: CIImage
        if kind == "unsupported" || kind == "nodes" {
            let payload = kind == "nodes" ? NodeURIImportUITestSupport.qrAddress : "unknown-velune://synthetic-unsupported-content"
            let filter = CIFilter.qrCodeGenerator(); filter.message = Data(payload.utf8); filter.correctionLevel = "M"
            guard let code = filter.outputImage else { throw QRCodeImageError.invalidImage }
            let bounds = code.extent.insetBy(dx: -4, dy: -4)
            picture = code.composited(over: CIImage(color: .white).cropped(to: bounds)).transformed(by: CGAffineTransform(scaleX: 6, y: 6))
        } else { picture = CIImage(color: .white).cropped(to: CGRect(x: 0, y: 0, width: 128, height: 128)) }
        guard let image = CIContext().createCGImage(picture, from: picture.extent) else { throw QRCodeImageError.invalidImage }
        let bytes = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(bytes, UTType.png.identifier as CFString, 1, nil) else { throw QRCodeImageError.invalidImage }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { throw QRCodeImageError.invalidImage }
        return bytes as Data
    }
}
@MainActor @Observable final class QRCodeImportUITestState {
    static let shared = QRCodeImportUITestState()
    var fetchCount = 0
}
struct QRCodeImportUITestFetcher: SubscriptionFetching {
    func fetch(_ url: URL, etag: String?) async throws -> DownloadedSubscription {
        await MainActor.run { QRCodeImportUITestState.shared.fetchCount += 1 }
        guard QRCodeImportUITestSupport.enabled, url.absoluteString == QRCodeImportUITestSupport.address else { throw SubscriptionDownloadError.transport }
        return await MainActor.run { DownloadedSubscription(content: NodeUITestDriver.configuration) }
    }
}
struct QRFixtureDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.png] }
    let bytes: Data
    init(_ bytes: Data = Data()) { self.bytes = bytes }
    init(configuration: ReadConfiguration) throws { bytes = configuration.file.regularFileContents ?? Data() }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper { FileWrapper(regularFileWithContents: bytes) }
}
struct QRCodeImportUITestFixtureView: View {
    let libraryCount: Int
    let notice: String?
    let onExport: () -> Void
    var body: some View {
        Section("合成测试记录") {
            Text("合成订阅请求：\(QRCodeImportUITestState.shared.fetchCount)").accessibilityIdentifier("qr-test-fetch-count")
            Text("资料库配置：\(libraryCount)").accessibilityIdentifier("qr-test-library-count")
            Button("测试：导出二维码图片", action: onExport).accessibilityIdentifier("qr-test-export-fixture")
            if let notice { Text(notice).accessibilityIdentifier("qr-test-fixture-notice") }
        }
    }
}
#endif
