import Foundation
import Testing
@testable import VeluneConfiguration

@Suite(.enabled(if: ProcessInfo.processInfo.environment["VELUNE_SUBSCRIPTION_FIXTURE_PORT"] != nil,
                "Use python3 scripts/test-swift.py to run the local HTTP fixture"))
struct SubscriptionDownloaderTests {
    private func url(_ path: String) -> URL {
        let port = ProcessInfo.processInfo.environment["VELUNE_SUBSCRIPTION_FIXTURE_PORT"]!
        return URL(string: "http://127.0.0.1:\(port)\(path)")!
    }

    @Test func fetchesContentAndServerProvidedUsage() async throws {
        let downloaded = try await SubscriptionDownloader().fetch(url("/ok?token=synthetic-marker"))
        #expect(downloaded.content == Data("rules:\n  - MATCH,DIRECT\n".utf8))
        #expect(downloaded.etag == "\"v1\"")
        #expect(downloaded.usage?.used == 8)
        #expect(downloaded.usage?.total == 100)
    }

    @Test func conditionalRequestReturnsNotModified() async throws {
        let downloaded = try await SubscriptionDownloader().fetch(url("/conditional"), etag: "\"v1\"")
        #expect(downloaded.content == nil)
        #expect(downloaded.usage?.used == 10)
    }

    @Test(arguments: ["/huge-declared", "/huge-stream"])
    func rejectsDeclaredAndStreamingOversize(_ path: String) async throws {
        await #expect(throws: SubscriptionDownloadError.oversized) {
            try await SubscriptionDownloader().fetch(url(path))
        }
    }

    @Test func mapsStatusAndEmptyResponseWithoutLeakingAddress() async throws {
        await #expect(throws: SubscriptionDownloadError.httpStatus(503)) {
            try await SubscriptionDownloader().fetch(url("/error?token=must-not-appear"))
        }
        await #expect(throws: SubscriptionDownloadError.empty) {
            try await SubscriptionDownloader().fetch(url("/empty"))
        }
    }

    @Test func followsRedirectAndDropsCrossOriginETag() async throws {
        let sameOrigin = try await SubscriptionDownloader().fetch(url("/redirect"))
        #expect(sameOrigin.content == Data("rules:\n  - MATCH,DIRECT\n".utf8))
        let otherOrigin = try await SubscriptionDownloader().fetch(url("/redirect-other-origin"), etag: "private-cache-marker")
        #expect(otherOrigin.content == Data("etag-absent".utf8))
    }

    @Test func rejectsUnsolicitedNotModifiedAfterCrossOriginRedirect() async throws {
        await #expect(throws: SubscriptionDownloadError.httpStatus(304)) {
            try await SubscriptionDownloader().fetch(url("/redirect-unconditional-304"), etag: "private-cache-marker")
        }
    }

    @Test func cancellationResumesExactlyOnce() async throws {
        let request = Task { try await SubscriptionDownloader().fetch(url("/slow")) }
        try await Task.sleep(for: .milliseconds(100))
        request.cancel()
        await #expect(throws: CancellationError.self) { try await request.value }
    }

    @Test func rejectsNonHTTPAndEmbeddedCredentials() async throws {
        for source in ["file:///tmp/secret", "ftp://example.invalid/config", "https://user:password@example.invalid/config"] {
            await #expect(throws: SubscriptionDownloadError.invalidURL) {
                try await SubscriptionDownloader().fetch(URL(string: source)!)
            }
        }
    }
}

struct SubscriptionUsageTests {
    @Test func doesNotInventUnknownOrInvalidUsage() {
        #expect(SubscriptionUsage.parse(nil) == nil)
        #expect(SubscriptionUsage.parse("unrelated=7; upload=-1; total=not-a-number") == nil)
        let parsed = SubscriptionUsage.parse("UPLOAD=3; download=5; total=100; expire=0")
        #expect(parsed?.used == 8)
        #expect(parsed?.expiresAt == nil)
        let overflowing = SubscriptionUsage.parse("upload=18446744073709551615; download=1; expire=18446744073709551615")
        #expect(overflowing?.used == nil)
        #expect(overflowing?.expiresAt == nil)
    }
}
