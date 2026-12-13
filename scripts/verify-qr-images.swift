// 用 Mac Vision 独立解码已捕获的 PNG；清单只保存预期摘要，不向日志输出链接。
import CryptoKit
import Foundation
import ImageIO
import Vision

@main enum QRImageVerifier {
    private struct Input: Decodable { let path: String; let expectedPayloadSHA256: String }
    private struct Outcome: Encodable {
        let filename: String
        let imageWidth: Int
        let imageHeight: Int
        let payloadBytes: Int
        let payloadSHA256: String
        let matched: Bool
        let decoder = "macOS Vision DetectBarcodesRequest"
    }
    static func main() async throws {
        guard CommandLine.arguments.count == 2 else {
            throw NSError(domain: "VeluneQRVerificationUsage", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "usage: verify-qr-images manifest.json"])
        }
        let manifest = URL(fileURLWithPath: CommandLine.arguments[1]).standardizedFileURL
        let inputs = try JSONDecoder().decode([Input].self, from: Data(contentsOf: manifest))
        guard !inputs.isEmpty, inputs.count <= 32 else { throw ProfileVerificationError.invalidManifest }
        var results: [Outcome] = []
        for input in inputs {
            let url = URL(fileURLWithPath: input.path, relativeTo: manifest.deletingLastPathComponent()).standardizedFileURL
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
                  let width = properties[kCGImagePropertyPixelWidth] as? Int,
                  let height = properties[kCGImagePropertyPixelHeight] as? Int else { throw ProfileVerificationError.invalidImage }
            var request = DetectBarcodesRequest(); request.symbologies = [.qr]
            let payloads = try await request.perform(on: url).compactMap(\.payloadString)
            guard payloads.count == 1, let payload = payloads.first else { throw ProfileVerificationError.unexpectedCodes }
            let bytes = Data(payload.utf8)
            let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
            guard digest == input.expectedPayloadSHA256 else { throw ProfileVerificationError.payloadMismatch }
            results.append(Outcome(filename: url.lastPathComponent, imageWidth: width, imageHeight: height,
                payloadBytes: bytes.count, payloadSHA256: digest, matched: true))
        }
        let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        print(String(decoding: try encoder.encode(results), as: UTF8.self))
    }
    private enum ProfileVerificationError: Error { case invalidManifest, invalidImage, unexpectedCodes, payloadMismatch }
}
