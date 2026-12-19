import CoreImage
import CryptoKit
import Foundation
import ImageIO
import Vision

public enum QRCodeImageError: Error, Equatable {
    case invalidImage, exceedsLimit, multipleFrames, noCode, tooManyCodes, payloadTooLarge, unavailable
    public var message: String {
        switch self {
        case .invalidImage: "无法读取这张图片，请选择清晰的二维码图片。"
        case .exceedsLimit: "图片过大，请缩小或裁剪后重试。上限为 16 MiB、4000 万像素，单边不超过 16384 像素。"
        case .multipleFrames: "请选择单张静态图片，不使用多帧图片。"
        case .noCode: "没有识别到二维码，请选择清晰的图片，或粘贴订阅地址。"
        case .tooManyCodes: "图片中的二维码过多，请裁剪后只保留需要的二维码。"
        case .payloadTooLarge: "二维码内容过长，无法读取，请改用订阅地址或 YAML 文件。"
        case .unavailable: "暂时无法识别图片，请重试，或粘贴订阅地址。"
        }
    }
}
public struct QRCodePayload: Identifiable, Sendable, Equatable {
    public let id: String
    public let text: String
    public init(text: String) throws {
        guard !text.isEmpty else { throw QRCodeImageError.noCode }
        guard text.utf8.count <= SubscriptionAddress.maximumUTF8Bytes else { throw QRCodeImageError.payloadTooLarge }
        self.text = text
        id = SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }
    public var subscriptionURL: URL? { try? SubscriptionAddress.parse(text) }
    public var containsNodeLinks: Bool { NodeURITextHint.recognizes(text) }
}
public protocol QRCodeImageReading: Sendable {
    func payloads(in image: Data) async throws -> [QRCodePayload]
}
public struct SystemQRCodeImageReader: QRCodeImageReading {
    public static let maximumBytes = 16 * 1024 * 1024
    public static let maximumPixels = 40_000_000
    public static let maximumDimension = 16384
    public static let thumbnailDimension = 2048
    public static let maximumCodes = 16
    public init() {}

    public func payloads(in image: Data) async throws -> [QRCodePayload] {
        try Task.checkCancellation()
        let task = Task.detached(priority: .userInitiated) { try await Self.decode(image) }
        let results = try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
        try Task.checkCancellation(); return results
    }
    private static func decode(_ bytes: Data) async throws -> [QRCodePayload] {
        try Task.checkCancellation()
        guard !bytes.isEmpty else { throw QRCodeImageError.invalidImage }
        guard bytes.count <= maximumBytes else { throw QRCodeImageError.exceedsLimit }
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(bytes as CFData, options) else { throw QRCodeImageError.invalidImage }
        let frameCount = CGImageSourceGetCount(source)
        guard frameCount > 0 else { throw QRCodeImageError.invalidImage }
        guard frameCount == 1 else { throw QRCodeImageError.multipleFrames }
        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, options) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int, width > 0, height > 0 else { throw QRCodeImageError.invalidImage }
        // 解码前先限制头部尺寸；乘法在维度上限检查之后进行。
        guard width <= maximumDimension, height <= maximumDimension, width * height <= maximumPixels else {
            throw QRCodeImageError.exceedsLimit
        }
        try Task.checkCancellation()
        let thumbnailOptions = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                kCGImageSourceCreateThumbnailWithTransform: true,
                                kCGImageSourceThumbnailMaxPixelSize: thumbnailDimension,
                                kCGImageSourceShouldCacheImmediately: true] as CFDictionary
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbnailOptions),
              image.width <= thumbnailDimension, image.height <= thumbnailDimension else { throw QRCodeImageError.invalidImage }
        let decoded: [String]
        #if targetEnvironment(simulator)
        // 模拟器未提供可用的 Vision 条码后端；只在此平台使用系统 Core Image QR 检测器。
        guard let detector = CIDetector(ofType: CIDetectorTypeQRCode, context: CIContext(),
                                       options: [CIDetectorAccuracy: CIDetectorAccuracyHigh]) else { throw QRCodeImageError.unavailable }
        decoded = detector.features(in: CIImage(cgImage: image)).compactMap { ($0 as? CIQRCodeFeature)?.messageString }
        #else
        var request = DetectBarcodesRequest(); request.symbologies = [.qr]
        do { decoded = try await request.perform(on: image).compactMap(\.payloadString) }
        catch is CancellationError { throw CancellationError() }
        catch { throw QRCodeImageError.unavailable }
        #endif
        try Task.checkCancellation()
        guard !decoded.isEmpty else { throw QRCodeImageError.noCode }
        guard decoded.count <= maximumCodes else { throw QRCodeImageError.tooManyCodes }
        var seen: Set<String> = []
        return try decoded.filter { seen.insert($0).inserted }.map { try QRCodePayload(text: $0) }
    }
}
