import Foundation
import ImageIO
import Testing
import Vision
@testable import VeluneConfiguration

private struct LinkValidator: ProfileValidating { func validate(_ content: Data) async throws {} }
private actor LinkFetcher: SubscriptionFetching {
    private(set) var calls = 0
    func fetch(_ url: URL, etag: String?) async throws -> DownloadedSubscription {
        calls += 1; return DownloadedSubscription(content: Data("rules: ['MATCH,DIRECT']".utf8))
    }
}
private final class LinkSecrets: ProfileSecretStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var sources: [UUID: URL] = [:]
    private(set) var requested: [UUID] = []
    func saveSource(_ url: URL, for id: UUID) { lock.withLock { sources[id] = url } }
    func source(for id: UUID) throws -> URL {
        try lock.withLock { requested.append(id); guard let source = sources[id] else { throw ProfileLibraryError.credentialsUnavailable }; return source }
    }
    func removeSource(for id: UUID) { lock.withLock { sources[id] = nil } }
}
private func linkRecord(id: UUID = UUID(), revision: UUID = UUID(), source: ProfileSourceKind = .subscription) -> ProfileRecord {
    ProfileRecord(id: id, name: "订阅", source: source, revisionID: revision, updatedAt: Date(), order: 0, usage: nil)
}
private extension ProfileLibrary {
    func linkTestRotateCredential(_ id: UUID, to credential: UUID) throws {
        try entity(id).sourceCredentialID = credential; try save()
    }
}
struct SubscriptionLinkTests {
    @Test func readsOnlyExplicitCurrentCredentialWithoutDownloadOrLibraryMutation() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let secrets = LinkSecrets(), fetcher = LinkFetcher()
        let library = try ProfileLibrary(root: root, secrets: secrets, fetcher: fetcher, validator: LinkValidator())
        let source = URL(string: "https://example.invalid/sub?token=synthetic%2Bsecret&x=%E7%95%8C#fragment")!
        let profile = try await library.addSubscription(name: "订阅", url: source)
        try await library.select(profile.id)
        let records = try await library.records(), journal = try await library.pendingSyncChanges()
        #expect(secrets.requested.isEmpty)
        let frozen = try await library.subscriptionLink(profileID: profile.id, expectedRevisionID: profile.revisionID)
        #expect(frozen.text == source.absoluteString && frozen.content == Data(source.absoluteString.utf8))
        let replacement = URL(string: "https://example.invalid/rotated?token=synthetic-new")!, credential = UUID()
        secrets.saveSource(replacement, for: credential)
        try await library.linkTestRotateCredential(profile.id, to: credential)
        let current = try await library.subscriptionLink(profileID: profile.id, expectedRevisionID: profile.revisionID)
        #expect(current.text == replacement.absoluteString && frozen.text == source.absoluteString)
        #expect(secrets.requested == [profile.id, credential])
        #expect(try await library.records() == records)
        #expect(try await library.pendingSyncChanges() == journal)
        #expect(try await library.selectedProfileID() == profile.id)
        #expect(await fetcher.calls == 1)
        await #expect(throws: ProfileLibraryError.revisionConflict) {
            try await library.subscriptionLink(profileID: profile.id, expectedRevisionID: UUID())
        }
        #expect(secrets.requested == [profile.id, credential])
        _ = try await library.remove(profile.id)
        await #expect(throws: ProfileLibraryError.notFound) {
            try await library.subscriptionLink(profileID: profile.id, expectedRevisionID: profile.revisionID)
        }
    }
    @Test func localAndMissingOrInvalidCredentialDoNotProduceShareableLink() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let secrets = LinkSecrets()
        let library = try ProfileLibrary(root: root, secrets: secrets, fetcher: LinkFetcher(), validator: LinkValidator())
        let local = try await library.importLocal(name: "本地", content: Data([65]))
        await #expect(throws: ProfileLibraryError.notSubscription) {
            try await library.subscriptionLink(profileID: local.id, expectedRevisionID: local.revisionID)
        }
        #expect(secrets.requested.isEmpty)
        let remote = try await library.addSubscription(name: "订阅", url: URL(string: "https://example.invalid")!)
        secrets.removeSource(for: remote.id)
        await #expect(throws: ProfileLibraryError.credentialsUnavailable) {
            try await library.subscriptionLink(profileID: remote.id, expectedRevisionID: remote.revisionID)
        }
        for text in ["file:///private/data", "https://user:password@example.invalid", "https://example.invalid/" + String(repeating: "a", count: 16384)] {
            #expect(throws: ProfileLibraryError.invalidSource) { try SubscriptionLinkSnapshot(record: remote, source: URL(string: text)!) }
        }
    }
    @Test func generatedPNGHasQuietZoneAndVisionReadsExactPayload() async throws {
        for suffix in ["?token=synthetic%2Bvalue&name=%E7%95%8C", "/" + String(repeating: "x", count: 500)] {
            let source = URL(string: "https://example.invalid" + suffix)!
            let snapshot = try SubscriptionLinkSnapshot(record: linkRecord(), source: source)
            let code = try SubscriptionQRCode.generate(snapshot)
            #expect(code.pixelSide == (code.modules + 8) * 6 && code.png.count < 1024 * 1024)
            let imageSource = try #require(CGImageSourceCreateWithData(code.png as CFData, nil))
            let image = try #require(CGImageSourceCreateImageAtIndex(imageSource, 0, nil))
            var request = DetectBarcodesRequest(); request.symbologies = [.qr]
            let results = try await request.perform(on: image)
            #expect(results.map(\.payloadString) == [snapshot.text])
            // 检查静区的真实像素，不能只依赖过滤器的尺寸声明。
            let width = image.width, height = image.height
            var pixels = [UInt8](repeating: 0, count: width * height * 4)
            let context = try #require(CGContext(data: &pixels, width: width, height: height, bitsPerComponent: 8,
                bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            for y in 0..<height {
                for x in 0..<width where x < 24 || y < 24 || x >= width - 24 || y >= height - 24 {
                    let i = (y * width + x) * 4
                    #expect(pixels[i] == 255 && pixels[i+1] == 255 && pixels[i+2] == 255 && pixels[i+3] == 255)
                }
            }
        }
    }
    @Test func longLinksRemainCompleteButQRStopsAtBound() throws {
        let prefix = "https://example.invalid/?token="
        for count in [SubscriptionQRCode.maximumUTF8Bytes, SubscriptionQRCode.maximumUTF8Bytes + 1] {
            let text = prefix + String(repeating: "x", count: count - prefix.utf8.count)
            let snapshot = try SubscriptionLinkSnapshot(record: linkRecord(), source: URL(string: text)!)
            #expect(snapshot.content.count == count && snapshot.text == text)
            if count <= SubscriptionQRCode.maximumUTF8Bytes { #expect(throws: Never.self) { try SubscriptionQRCode.generate(snapshot) } }
            else { #expect(throws: SubscriptionQRCodeError.tooLong) { try SubscriptionQRCode.generate(snapshot) } }
        }
    }
}

@MainActor private final class HeldLinkProvider: SubscriptionLinkProviding {
    var reply: SubscriptionLinkSnapshot
    var error: (any Error)?
    var hold = false
    private var pending: CheckedContinuation<SubscriptionLinkSnapshot, any Error>?
    private var waiter: CheckedContinuation<Void, Never>?
    init(_ reply: SubscriptionLinkSnapshot) { self.reply = reply }
    func subscriptionLink(profileID: UUID, expectedRevisionID: UUID) async throws -> SubscriptionLinkSnapshot {
        if hold { hold = false; return try await withCheckedThrowingContinuation { pending = $0; waiter?.resume(); waiter = nil } }
        if let error { throw error }; return reply
    }
    func wait() async { if pending != nil { return }; await withCheckedContinuation { waiter = $0 } }
    func answer(_ value: SubscriptionLinkSnapshot) { pending?.resume(returning: value); pending = nil }
}
@MainActor struct SubscriptionLinkControllerTests {
    @Test func closeClearsAddressQRAndFencesLateRead() async throws {
        let record = linkRecord(), snapshot = try SubscriptionLinkSnapshot(record: record, source: URL(string: "https://example.invalid")!)
        let provider = HeldLinkProvider(snapshot), controller = SubscriptionLinkController(provider: provider)
        await controller.bind(record); await controller.showQRCode()
        #expect(controller.snapshot == snapshot && controller.qrCode != nil)
        controller.hideQRCode(); #expect(controller.qrCode == nil && !controller.qrGenerating)
        provider.hold = true; let work = Task { await controller.reload() }; await provider.wait()
        controller.close(); provider.answer(snapshot); await work.value
        #expect(controller.snapshot == nil && controller.qrCode == nil && controller.readAt == nil && !controller.loading)
    }
    @Test func newerBindingAndReadFailureCannotExposePreviousAddress() async throws {
        let first = linkRecord(), next = linkRecord()
        let old = try SubscriptionLinkSnapshot(record: first, source: URL(string: "https://example.invalid/old")!)
        let new = try SubscriptionLinkSnapshot(record: next, source: URL(string: "https://example.invalid/new")!)
        let provider = HeldLinkProvider(old), controller = SubscriptionLinkController(provider: provider)
        provider.hold = true; let work = Task { await controller.bind(first) }; await provider.wait()
        provider.reply = new; await controller.bind(next); provider.answer(old); await work.value
        #expect(controller.snapshot == new)
        provider.error = NSError(domain: "synthetic-private-token", code: 1); await controller.reload()
        #expect(controller.snapshot == nil && controller.failure == .unavailable)
        #expect(controller.failure?.message.contains("synthetic-private-token") == false)
        provider.error = nil; provider.reply = old; await controller.reload()
        #expect(controller.snapshot == nil && controller.failure == .changed)
        await controller.bind(nil); #expect(controller.snapshot == nil && controller.failure == .missing)
    }
    @Test func QRCapacityFailureKeepsFullTextAndCanBeHidden() async throws {
        let record = linkRecord(), snapshot = try SubscriptionLinkSnapshot(record: record,
            source: URL(string: "https://example.invalid/" + String(repeating: "x", count: 2048))!)
        let controller = SubscriptionLinkController(provider: HeldLinkProvider(snapshot))
        await controller.bind(record); await controller.showQRCode()
        #expect(controller.snapshot == snapshot && controller.qrCode == nil && controller.qrFailure?.contains("链接过长") == true)
        controller.hideQRCode(); #expect(controller.qrFailure == nil)
    }
}
