import Foundation
import Testing
@testable import VeluneTunnel

@Suite struct SiteConnectivityTests {
    @Test func defaultTargetsCoverBothDomesticAndInternationalWithUniqueHTTPSURLs() {
        let targets = SiteProbeTarget.defaultTargets
        let ids = Set(targets.map(\.id))
        #expect(ids.count == targets.count)
        let domestic = targets.filter { $0.category == .domestic }
        let international = targets.filter { $0.category == .international }
        #expect(domestic.count >= 5)
        #expect(international.count >= 5)
        for target in targets {
            #expect(target.url.scheme == "https")
            #expect(!(target.url.host ?? "").isEmpty)
        }
        let douyin = targets.first { $0.id == "douyin" }
        #expect(douyin?.url.host == "www.douyin.com")
        #expect(douyin?.url.path == "/favicon.ico")
        #expect(douyin?.method == "HEAD")
        let weixin = targets.first { $0.id == "weixin" }
        #expect(weixin?.method == "GET")
    }

    @Test func evaluatorClassifiesHTTPStatusesAndAveragesReachableLatencies() {
        #expect(SiteProbeEvaluator.classify(statusCode: 204, latencyMs: 120, dnsMs: 12) == .reachable(statusCode: 204, latencyMs: 120, dnsMs: 12))
        #expect(SiteProbeEvaluator.classify(statusCode: 204, latencyMs: 120, dnsMs: 12, totalLatencyMs: 420) == .reachable(statusCode: 204, latencyMs: 120, dnsMs: 12, totalLatencyMs: 420))
        #expect(SiteProbeEvaluator.classify(statusCode: 302, latencyMs: 80, dnsMs: nil) == .reachable(statusCode: 302, latencyMs: 80, dnsMs: nil))
        #expect(SiteProbeEvaluator.classify(statusCode: 403, latencyMs: 150, dnsMs: 20) == .restricted(statusCode: 403, latencyMs: 150, dnsMs: 20))
        #expect(SiteProbeEvaluator.classify(statusCode: 502, latencyMs: 300, dnsMs: 10, totalLatencyMs: 500) == .failed(reason: "HTTP 502", latencyMs: 500))

        let avg = SiteProbeEvaluator.averageLatencyMs(for: [
            .reachable(statusCode: 200, latencyMs: 100, dnsMs: 10),
            .restricted(statusCode: 403, latencyMs: 200, dnsMs: 20),
            .failed(reason: "连接超时", latencyMs: 8000),
            .idle
        ])
        #expect(avg == 150)
        #expect(SiteProbeEvaluator.averageLatencyMs(for: [.failed(reason: "连接超时", latencyMs: 8000), .idle]) == nil)
    }

    @Test func evaluatorMapsURLErrorReasonsInChinese() {
        #expect(SiteProbeEvaluator.failureReason(for: URLError(.timedOut)) == "连接超时")
        #expect(SiteProbeEvaluator.failureReason(for: URLError(.cannotFindHost)) == "DNS 解析失败")
        #expect(SiteProbeEvaluator.failureReason(for: URLError(.notConnectedToInternet)) == "当前无网络")
        #expect(SiteProbeEvaluator.failureReason(for: URLError(.secureConnectionFailed)) == "TLS 握手失败")
    }

    @MainActor @Test func controllerStartsIdleWithNilCompactSummary() {
        let controller = SiteConnectivityController()
        #expect(!controller.isTesting)
        #expect(controller.compactSummary == nil)
        #expect(controller.reachableCount(for: .domestic).ok == 0)
        #expect(controller.reachableCount(for: .international).ok == 0)
        #expect(controller.averageLatencyMs(for: .domestic) == nil)
    }
}
