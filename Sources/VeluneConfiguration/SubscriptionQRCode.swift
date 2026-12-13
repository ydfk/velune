import CoreImage
import CoreImage.CIFilterBuiltins
import ImageIO
import UniformTypeIdentifiers

public enum SubscriptionQRCodeError: Error, Sendable { case tooLong, unavailable }

// 功能二维码使用黑白整数像素和四模块静区，不加 Logo 或装饰；PNG 仅留在内存。
public struct SubscriptionQRCode: Sendable, Equatable {
    public static let maximumUTF8Bytes = 2048
    public let png: Data
    // Core Image 输出的栅格边长，含生成器自带留白；不是 QR 版本的符号模块数。
    public let modules: Int
    public let pixelSide: Int
    public static let quietZone = 4
    public static let pixelsPerModule = 6

    public static func generate(_ link: SubscriptionLinkSnapshot) throws -> Self {
        try Task.checkCancellation()
        guard link.content.count <= maximumUTF8Bytes else { throw SubscriptionQRCodeError.tooLong }
        let filter = CIFilter.qrCodeGenerator()
        filter.message = link.content; filter.correctionLevel = "M"
        guard let code = filter.outputImage else { throw SubscriptionQRCodeError.unavailable }
        let modules = Int(code.extent.width)
        guard modules >= 21, modules <= 177, code.extent.width == code.extent.height else { throw SubscriptionQRCodeError.unavailable }
        let border = CGFloat(quietZone), scale = CGFloat(pixelsPerModule)
        let bounds = CGRect(x: 0, y: 0, width: CGFloat(modules) + 2 * border, height: CGFloat(modules) + 2 * border)
        let white = CIImage(color: .white).cropped(to: bounds)
        let image = code.transformed(by: CGAffineTransform(translationX: border - code.extent.minX, y: border - code.extent.minY))
            .composited(over: white).transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        guard let rendered = CIContext(options: [.useSoftwareRenderer: true]).createCGImage(image, from: image.extent) else {
            throw SubscriptionQRCodeError.unavailable
        }
        let encoded = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(encoded, UTType.png.identifier as CFString, 1, nil) else {
            throw SubscriptionQRCodeError.unavailable
        }
        CGImageDestinationAddImage(destination, rendered, nil)
        guard CGImageDestinationFinalize(destination) else { throw SubscriptionQRCodeError.unavailable }
        try Task.checkCancellation()
        return Self(png: encoded as Data, modules: modules, pixelSide: rendered.width)
    }
}
