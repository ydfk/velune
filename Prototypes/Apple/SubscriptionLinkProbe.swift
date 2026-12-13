import CoreTransferable
import CoreImage
import Foundation
import UniformTypeIdentifiers
import Vision

private struct LinkProbeFetcher: SubscriptionFetching {
    func fetch(_ url: URL, etag: String?) async throws -> DownloadedSubscription {
        DownloadedSubscription(content: Data("mode: rule\nrules: ['MATCH,DIRECT']\n".utf8))
    }
}
enum SubscriptionLinkProbe {
    private struct Outcome: Encodable {
        let bytes: Int
        let modules: Int
        let pngPixelSide: Int
        let textTransferExact: Bool
        let pngTransferExact: Bool
        let imageReaderExact: Bool
        let decoder: String
        let decodedPayloadExact: Bool
        let libraryUnchanged: Bool
    }
    static func verify() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("velune-link-probe-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let validator = try CoreProfileValidator(directory: root.appendingPathComponent("validation"))
        let library = try ProfileLibrary(root: root.appendingPathComponent("library"),
            secrets: KeychainProfileSecrets(service: "dev.velune.prototype.link-probe"), fetcher: LinkProbeFetcher(), validator: validator)
        var outcomes: [Outcome] = []
        for source in ["https://example.invalid/sub?token=synthetic%2Bvalue&name=%E7%95%8C",
                       "https://example.invalid/" + String(repeating: "x", count: 500)] {
            let record = try await library.addSubscription(name: "合成链接", url: URL(string: source)!)
            try await library.select(record.id)
            let journal = try await library.pendingSyncChanges(), records = try await library.records()
            let snapshot = try await library.subscriptionLink(profileID: record.id, expectedRevisionID: record.revisionID)
            let transferred = try await SubscriptionLinkShareItem(snapshot: snapshot).exported(as: .plainText)
            let qr = try SubscriptionQRCode.generate(snapshot)
            let png = try await SubscriptionQRShareItem(code: qr).exported(as: .png)
            let received = try await SystemQRCodeImageReader().payloads(in: png)
            guard received.map(\.text) == [source], received.first?.subscriptionURL?.absoluteString == source else {
                throw ProfileLibraryError.invalidContent
            }
            let decoded: [String], decoder: String
            #if targetEnvironment(simulator)
            guard let image = CIImage(data: png),
                  let detector = CIDetector(ofType: CIDetectorTypeQRCode, context: CIContext(),
                                            options: [CIDetectorAccuracy: CIDetectorAccuracyHigh]) else { throw ProfileLibraryError.invalidContent }
            decoded = detector.features(in: image).compactMap { ($0 as? CIQRCodeFeature)?.messageString }
            decoder = "CoreImage-simulator"
            #else
            var request = DetectBarcodesRequest(); request.symbologies = [.qr]
            decoded = try await request.perform(on: png).compactMap(\.payloadString)
            decoder = "Vision"
            #endif
            guard snapshot.text == source, transferred == Data(source.utf8), png == qr.png,
                  decoded == [source],
                  try await library.records() == records, try await library.pendingSyncChanges() == journal,
                  try await library.selectedProfileID() == record.id else { throw ProfileLibraryError.invalidContent }
            outcomes.append(Outcome(bytes: transferred.count, modules: qr.modules, pngPixelSide: qr.pixelSide,
                textTransferExact: true, pngTransferExact: true, imageReaderExact: true, decoder: decoder, decodedPayloadExact: true, libraryUnchanged: true))
            let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            try png.write(to: documents.appendingPathComponent("subscription-link-probe-" + String(outcomes.count) + ".png"), options: .atomic)
            _ = try await library.remove(record.id)
        }
        let directory = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(outcomes).write(to: directory.appendingPathComponent("subscription-link-probe-result.json"), options: .atomic)
    }
}
