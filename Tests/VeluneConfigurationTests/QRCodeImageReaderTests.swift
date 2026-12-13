import Foundation
import CoreGraphics
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import VeluneConfiguration

private func readerRecord() -> ProfileRecord {
    ProfileRecord(id: UUID(), name: "图片", source: .subscription, revisionID: UUID(), updatedAt: Date(), order: 0, usage: nil)
}
private func qrBytes(_ text: String) throws -> Data {
    try SubscriptionQRCode.generate(SubscriptionLinkSnapshot(record: readerRecord(), source: URL(string: text)!)).png
}
private func image(_ bytes: Data) throws -> CGImage {
    let source = try #require(CGImageSourceCreateWithData(bytes as CFData, nil))
    return try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
}
private func encoded(_ image: CGImage, type: UTType = .png, frames: Int = 1, orientation: Int = 1) throws -> Data {
    let result = NSMutableData()
    let destination = try #require(CGImageDestinationCreateWithData(result, type.identifier as CFString, frames, nil))
    for _ in 0..<frames {
        CGImageDestinationAddImage(destination, image, [kCGImagePropertyOrientation: orientation,
            kCGImageDestinationLossyCompressionQuality: 1] as CFDictionary)
    }
    #expect(CGImageDestinationFinalize(destination)); return result as Data
}
private func canvas(_ codes: [Data], side: Int = 400, columns: Int = 2) throws -> CGImage {
    let rows = max(1, (codes.count + columns - 1) / columns), width = columns * side, height = rows * side
    let context = try #require(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    context.setFillColor(CGColor(gray: 1, alpha: 1)); context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    context.interpolationQuality = .none
    for (index, bytes) in codes.enumerated() {
        let code = try image(bytes), length = min(side - 40, code.width)
        context.draw(code, in: CGRect(x: (index % columns) * side + (side - length) / 2,
                                     y: (index / columns) * side + (side - length) / 2, width: length, height: length))
    }
    return try #require(context.makeImage())
}
struct QRCodeImageReaderTests {
    @Test func actualVisionReadsGeneratedAndCompositeImagesWithoutFetching() async throws {
        let reader = SystemQRCodeImageReader()
        let first = "https://example.invalid/a?token=synthetic%2Bvalue"
        let second = "https://example.invalid/b#fragment"
        #expect(try await reader.payloads(in: qrBytes(first)).map(\.text) == [first])
        let multiple = try await reader.payloads(in: encoded(canvas([qrBytes(first), qrBytes(second)])))
        #expect(Set(multiple.map(\.text)) == [first, second])
        #expect(multiple.allSatisfy { $0.subscriptionURL != nil })
        let duplicates = try await reader.payloads(in: encoded(canvas([qrBytes(first), qrBytes(first)])))
        #expect(duplicates.count == 1 && duplicates.first?.text == first)
    }
    @Test func actualReaderHandlesOrientedJPEGAndLargeBoundedThumbnail() async throws {
        let text = "https://example.invalid/orientation?token=synthetic"
        let picture = try canvas([qrBytes(text)], side: 400, columns: 2)
        let jpeg = try encoded(picture, type: .jpeg, orientation: 6)
        #expect(try await SystemQRCodeImageReader().payloads(in: jpeg).map(\.text) == [text])
        let context = try #require(CGContext(data: nil, width: 3200, height: 2400, bitsPerComponent: 8, bytesPerRow: 3200 * 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(gray: 1, alpha: 1)); context.fill(CGRect(x: 0, y: 0, width: 3200, height: 2400))
        context.interpolationQuality = .none; context.draw(try image(qrBytes(text)), in: CGRect(x: 800, y: 600, width: 1600, height: 1600))
        let large = try #require(context.makeImage())
        #expect(try await SystemQRCodeImageReader().payloads(in: encoded(large)).map(\.text) == [text])
    }
    @Test func rejectsInvalidOversizedMultiframeAndBlankImages() async throws {
        let reader = SystemQRCodeImageReader()
        await #expect(throws: QRCodeImageError.invalidImage) { try await reader.payloads(in: Data()) }
        await #expect(throws: QRCodeImageError.exceedsLimit) { try await reader.payloads(in: Data(repeating: 0, count: SystemQRCodeImageReader.maximumBytes + 1)) }
        await #expect(throws: QRCodeImageError.invalidImage) { try await reader.payloads(in: Data("not an image".utf8)) }
        let blank = try canvas([])
        await #expect(throws: QRCodeImageError.noCode) { try await reader.payloads(in: encoded(blank)) }
        let animated = try encoded(blank, type: .gif, frames: 2)
        await #expect(throws: QRCodeImageError.multipleFrames) { try await reader.payloads(in: animated) }
    }
    @Test func imageMetadataLimitsAreAppliedBeforeRasterDecode() async throws {
        for (width, height) in [(20000, 1), (10000, 4001)] {
            // 有效灰度图片只需每像素一字节，避免用截断或不自洽的头部冒充大图。
            let pixels = Data(repeating: 255, count: width * height)
            let provider = try #require(CGDataProvider(data: pixels as CFData))
            let picture = try #require(CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 8,
                bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGBitmapInfo(rawValue: 0),
                provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
            let bytes = try encoded(picture)
            #expect(bytes.count <= SystemQRCodeImageReader.maximumBytes)
            let source = try #require(CGImageSourceCreateWithData(bytes as CFData, [kCGImageSourceShouldCache: false] as CFDictionary))
            let properties = try #require(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
            #expect(properties[kCGImagePropertyPixelWidth] as? Int == width)
            #expect(properties[kCGImagePropertyPixelHeight] as? Int == height)
            await #expect(throws: QRCodeImageError.exceedsLimit) { try await SystemQRCodeImageReader().payloads(in: bytes) }
        }
    }
    @Test func payloadIdentityAndSubscriptionClassificationDoNotAcceptOtherActions() throws {
        let link = try QRCodePayload(text: "https://example.invalid/?x=%2B#fragment")
        #expect(link.id.count == 64 && link.subscriptionURL?.absoluteString == link.text)
        #expect(try QRCodePayload(text: link.text).id == link.id)
        for text in ["file:///private/file", "javascript:alert(1)", "https://user:pass@example.invalid", "https://example.invalid/\n", "https://example.invalid/a b", "ss://synthetic"] {
            #expect(try QRCodePayload(text: text).subscriptionURL == nil)
        }
        #expect(throws: QRCodeImageError.payloadTooLarge) { try QRCodePayload(text: String(repeating: "x", count: 16385)) }
        #expect(throws: QRCodeImageError.noCode) { try QRCodePayload(text: "") }
    }
}

@MainActor private final class HeldImageReader: QRCodeImageReading {
    var values: [QRCodePayload]
    var error: (any Error)?
    var hold = false
    private var pending: CheckedContinuation<[QRCodePayload], any Error>?
    private var waiter: CheckedContinuation<Void, Never>?
    init(_ text: String) throws { values = [try QRCodePayload(text: text)] }
    func payloads(in image: Data) async throws -> [QRCodePayload] {
        if hold { hold = false; return try await withCheckedThrowingContinuation { pending = $0; waiter?.resume(); waiter = nil } }
        if let error { throw error }; return values
    }
    func wait() async { if pending != nil { return }; await withCheckedContinuation { waiter = $0 } }
    func answer(_ values: [QRCodePayload]) { pending?.resume(returning: values); pending = nil }
}
@MainActor struct QRCodeImportControllerTests {
    @Test func closeFencesLateImageResultAndDoesNotRetainPayload() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data([1]).write(to: file); defer { try? FileManager.default.removeItem(at: file) }
        let reader = try HeldImageReader("https://example.invalid/old"), controller = QRCodeImportController(reader: reader)
        await controller.read(file); #expect(controller.payloads == reader.values)
        reader.hold = true; let work = Task { await controller.read(file) }; await reader.wait()
        controller.close(); reader.answer(reader.values); await work.value
        #expect(controller.payloads.isEmpty && !controller.reading && controller.failure == nil)
    }
    @Test func laterFileWinsAndFailureCannotRetainOldCandidate() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data([1]).write(to: file); defer { try? FileManager.default.removeItem(at: file) }
        let reader = try HeldImageReader("https://example.invalid/old"), controller = QRCodeImportController(reader: reader)
        let old = reader.values; reader.hold = true
        let work = Task { await controller.read(file) }; await reader.wait()
        reader.values = [try QRCodePayload(text: "https://example.invalid/new")]; await controller.read(file)
        reader.answer(old); await work.value; #expect(controller.payloads == reader.values)
        reader.error = NSError(domain: "synthetic-private-token", code: 1); await controller.read(file)
        #expect(controller.payloads.isEmpty && controller.failure?.contains("synthetic-private-token") == false)
        reader.error = nil; reader.values = []; await controller.read(file)
        #expect(controller.payloads.isEmpty && controller.failure != nil)
    }
    @Test func invalidFileAndCancellationDoNotProduceCandidate() async throws {
        let controller = QRCodeImportController()
        await controller.read(URL(string: "https://example.invalid/not-a-local-file")!)
        #expect(controller.payloads.isEmpty && controller.failure != nil && !controller.reading)
        let work = Task { try await SystemQRCodeImageReader().payloads(in: Data([1])) }; work.cancel()
        await #expect(throws: CancellationError.self) { try await work.value }
    }
}
