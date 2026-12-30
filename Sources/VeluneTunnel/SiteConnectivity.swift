import Foundation
import Observation

/// 站点访问测试分类：覆盖国内常用站点与国外常用站点。
public enum SiteProbeCategory: String, CaseIterable, Identifiable, Sendable {
    case domestic
    case international

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .domestic: return "国内常用"
        case .international: return "国外常用"
        }
    }

    public var symbol: String {
        switch self {
        case .domestic: return "house.and.flag"
        case .international: return "globe"
        }
    }
}

/// 单个探测目标定义（不含任何隐私或用户数据）。
public struct SiteProbeTarget: Identifiable, Hashable, Sendable {
    public let id: String
    public let name: String
    public let category: SiteProbeCategory
    public let url: URL
    public let method: String
    public let note: String

    public init(id: String, name: String, category: SiteProbeCategory, url: URL, method: String = "HEAD", note: String) {
        self.id = id
        self.name = name
        self.category = category
        self.url = url
        self.method = method
        self.note = note
    }

    public var host: String {
        url.host ?? url.absoluteString
    }

    /// 内置 12 个轻量代表性站点（国内 6 + 国外 6）。
    public static let defaultTargets: [SiteProbeTarget] = [
        // 国内常用
        SiteProbeTarget(id: "baidu", name: "百度", category: .domestic, url: URL(string: "https://www.baidu.com")!, method: "HEAD", note: "综合搜索 / 百度 CDN"),
        SiteProbeTarget(id: "weixin", name: "微信", category: .domestic, url: URL(string: "https://weixin.qq.com")!, method: "GET", note: "腾讯微信生态"),
        SiteProbeTarget(id: "bilibili", name: "哔哩哔哩", category: .domestic, url: URL(string: "https://www.bilibili.com")!, method: "HEAD", note: "视频 / 国内 CDN"),
        SiteProbeTarget(id: "taobao", name: "淘宝", category: .domestic, url: URL(string: "https://www.taobao.com")!, method: "HEAD", note: "阿里系 / 电商 CDN"),
        SiteProbeTarget(id: "douyin", name: "抖音", category: .domestic, url: URL(string: "https://www.douyin.com/favicon.ico")!, method: "HEAD", note: "字节跳动系 CDN"),
        SiteProbeTarget(id: "apple-cn", name: "苹果中国", category: .domestic, url: URL(string: "https://www.apple.com.cn")!, method: "HEAD", note: "Apple 国内服务"),
        // 国外常用
        SiteProbeTarget(id: "google", name: "Google", category: .international, url: URL(string: "https://www.google.com/generate_204")!, method: "GET", note: "谷歌连通性基准"),
        SiteProbeTarget(id: "youtube", name: "YouTube", category: .international, url: URL(string: "https://www.youtube.com/generate_204")!, method: "GET", note: "视频流媒体"),
        SiteProbeTarget(id: "github", name: "GitHub", category: .international, url: URL(string: "https://github.com")!, method: "HEAD", note: "代码托管"),
        SiteProbeTarget(id: "cloudflare", name: "Cloudflare", category: .international, url: URL(string: "https://cp.cloudflare.com/generate_204")!, method: "GET", note: "国际边缘 CDN"),
        SiteProbeTarget(id: "chatgpt", name: "ChatGPT", category: .international, url: URL(string: "https://chatgpt.com")!, method: "HEAD", note: "OpenAI 服务"),
        SiteProbeTarget(id: "telegram", name: "Telegram", category: .international, url: URL(string: "https://telegram.org")!, method: "HEAD", note: "海外即时通讯")
    ]
}

/// 单个站点测试结果状态。
public enum SiteProbeState: Equatable, Sendable {
    case idle
    case testing
    case reachable(statusCode: Int, latencyMs: Int, dnsMs: Int?, totalLatencyMs: Int? = nil)
    case restricted(statusCode: Int, latencyMs: Int, dnsMs: Int?, totalLatencyMs: Int? = nil)
    case failed(reason: String, latencyMs: Int?)

    public var isSuccess: Bool {
        switch self {
        case .reachable, .restricted: return true
        default: return false
        }
    }

    public var latencyMs: Int? {
        switch self {
        case .reachable(_, let ms, _, _), .restricted(_, let ms, _, _): return ms
        case .failed(_, let ms): return ms
        default: return nil
        }
    }

    public var dnsMs: Int? {
        switch self {
        case .reachable(_, _, let dns, _), .restricted(_, _, let dns, _): return dns
        default: return nil
        }
    }

    public var totalLatencyMs: Int? {
        switch self {
        case .reachable(_, _, _, let total), .restricted(_, _, _, let total): return total
        case .failed(_, let ms): return ms
        default: return nil
        }
    }
}

/// 可选本地 HTTP/HTTPS 代理覆盖（供 macOS「仅本地端口」运行态下经由混合端口实测）。
public struct SiteProbeProxyOverride: Equatable, Sendable {
    public let host: String
    public let port: Int

    public init(host: String = "127.0.0.1", port: Int) {
        self.host = host
        self.port = port
    }
}

/// 纯函数结果判定与统计工具（便于单元测试）。
public enum SiteProbeEvaluator {
    public static func classify(statusCode: Int, latencyMs: Int, dnsMs: Int?, totalLatencyMs: Int? = nil) -> SiteProbeState {
        let clampedLatency = max(0, latencyMs)
        let clampedDNS = dnsMs.map { max(0, $0) }
        let clampedTotal = totalLatencyMs.map { max(0, $0) }
        switch statusCode {
        case 200...399:
            return .reachable(statusCode: statusCode, latencyMs: clampedLatency, dnsMs: clampedDNS, totalLatencyMs: clampedTotal)
        case 403, 405, 429:
            return .restricted(statusCode: statusCode, latencyMs: clampedLatency, dnsMs: clampedDNS, totalLatencyMs: clampedTotal)
        default:
            return .failed(reason: "HTTP \(statusCode)", latencyMs: clampedTotal ?? clampedLatency)
        }
    }

    public static func failureReason(for error: any Error) -> String {
        if let urlError = error as? URLError {
            switch urlError.code {
            case .timedOut: return "连接超时"
            case .cannotFindHost, .dnsLookupFailed: return "DNS 解析失败"
            case .cannotConnectToHost: return "无法连接服务器"
            case .networkConnectionLost: return "连接中断"
            case .notConnectedToInternet: return "当前无网络"
            case .secureConnectionFailed, .serverCertificateUntrusted, .serverCertificateHasBadDate,
                 .serverCertificateNotYetValid, .serverCertificateHasUnknownRoot:
                return "TLS 握手失败"
            case .dataNotAllowed: return "系统限制网络"
            case .cancelled: return "已取消"
            default: return "网络错误 (\(urlError.code.rawValue))"
            }
        }
        if error is CancellationError {
            return "已取消"
        }
        return "访问失败"
    }

    public static func averageLatencyMs(for states: [SiteProbeState]) -> Int? {
        let values = states.compactMap { state -> Int? in
            switch state {
            case .reachable(_, let ms, _, _), .restricted(_, let ms, _, _): return ms
            default: return nil
            }
        }
        guard !values.isEmpty else { return nil }
        return values.reduce(0, +) / values.count
    }
}

/// 轻量 HTTP/HTTPS 探测执行器：禁用缓存与 Cookie，捕获真实 HTTP RTT、DNS 与首连总耗时，并阻止多跳重定向失真。
public enum SiteProbeRunner {
    public static func probe(_ target: SiteProbeTarget, proxyOverride: SiteProbeProxyOverride? = nil) async -> SiteProbeState {
        let initial = await performRequest(target, method: target.method, addRangeHeader: false, proxyOverride: proxyOverride)
        if case .restricted(let statusCode, _, _, _) = initial, statusCode == 405, target.method == "HEAD" {
            return await performRequest(target, method: "GET", addRangeHeader: true, proxyOverride: proxyOverride)
        }
        return initial
    }

    private static func performRequest(
        _ target: SiteProbeTarget,
        method: String,
        addRangeHeader: Bool,
        proxyOverride: SiteProbeProxyOverride?
    ) async -> SiteProbeState {
        let config = URLSessionConfiguration.ephemeral
        config.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.timeoutIntervalForRequest = 8
        config.timeoutIntervalForResource = 10
        config.waitsForConnectivity = false
        #if os(macOS)
        if let proxyOverride, (1...65535).contains(proxyOverride.port) {
            config.connectionProxyDictionary = [
                "HTTPEnable": 1,
                "HTTPProxy": proxyOverride.host,
                "HTTPPort": proxyOverride.port,
                "HTTPSEnable": 1,
                "HTTPSProxy": proxyOverride.host,
                "HTTPSPort": proxyOverride.port
            ]
        }
        #endif

        let delegate = SiteProbeMetricsDelegate()
        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }

        var request = URLRequest(url: target.url)
        request.httpMethod = method
        request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        request.timeoutInterval = 8
        request.setValue(
            "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15",
            forHTTPHeaderField: "User-Agent"
        )
        let shouldSendRange = addRangeHeader || (method == "GET" && !target.url.path.hasSuffix("generate_204"))
        if shouldSendRange {
            request.setValue("bytes=0-0", forHTTPHeaderField: "Range")
        }

        let start = ContinuousClock.now
        do {
            let (_, response) = try await session.data(for: request)
            let wallClockMs = elapsedMilliseconds(since: start)
            guard let http = response as? HTTPURLResponse else {
                return .failed(reason: "响应无效", latencyMs: wallClockMs)
            }
            let totalMs = delegate.totalMilliseconds ?? wallClockMs
            let primaryMs = delegate.httpRTTMilliseconds ?? totalMs
            return SiteProbeEvaluator.classify(
                statusCode: http.statusCode,
                latencyMs: primaryMs,
                dnsMs: delegate.dnsMilliseconds,
                totalLatencyMs: totalMs
            )
        } catch {
            let latencyMs = elapsedMilliseconds(since: start)
            return .failed(reason: SiteProbeEvaluator.failureReason(for: error), latencyMs: latencyMs)
        }
    }

    private static func elapsedMilliseconds(since start: ContinuousClock.Instant) -> Int {
        let elapsed = ContinuousClock.now - start
        let seconds = Double(elapsed.components.seconds)
        let attoseconds = Double(elapsed.components.attoseconds) / 1e18
        return max(0, Int(((seconds + attoseconds) * 1000.0).rounded()))
    }
}

private final class SiteProbeMetricsDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var recordedDNSMs: Int?
    private var recordedHTTPRTTMs: Int?
    private var recordedTotalMs: Int?

    var dnsMilliseconds: Int? {
        lock.withLock { recordedDNSMs }
    }

    var httpRTTMilliseconds: Int? {
        lock.withLock { recordedHTTPRTTMs }
    }

    var totalMilliseconds: Int? {
        lock.withLock { recordedTotalMs }
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        // 阻止跟随重定向，直接记录首跳真实状态码与往返延迟。
        completionHandler(nil)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didFinishCollecting metrics: URLSessionTaskMetrics
    ) {
        guard let transaction = metrics.transactionMetrics.first(where: { $0.resourceFetchType == .networkLoad })
                ?? metrics.transactionMetrics.first else {
            return
        }
        let dnsMs: Int? = {
            guard let start = transaction.domainLookupStartDate, let end = transaction.domainLookupEndDate else { return nil }
            return max(0, Int((end.timeIntervalSince(start) * 1000.0).rounded()))
        }()
        // 对齐 Mihomo unified-delay 口径：取请求发出至收到首包响应头的真实 HTTP 往返延迟（不含冷 TCP/TLS 握手）。
        let httpRTTMs: Int? = {
            guard let start = transaction.requestStartDate, let end = transaction.responseStartDate else { return nil }
            return max(0, Int((end.timeIntervalSince(start) * 1000.0).rounded()))
        }()
        let totalMs: Int? = {
            guard let start = transaction.fetchStartDate, let end = transaction.responseStartDate else { return nil }
            return max(0, Int((end.timeIntervalSince(start) * 1000.0).rounded()))
        }()
        lock.withLock {
            recordedDNSMs = dnsMs
            recordedHTTPRTTMs = httpRTTMs
            recordedTotalMs = totalMs
        }
    }
}

/// 站点访问测试控制器：有界并发（最多 4 并发）防止突发连接打满 iOS 50 MiB 扩展配额。
@MainActor @Observable public final class SiteConnectivityController {
    public let targets: [SiteProbeTarget]
    public private(set) var states: [String: SiteProbeState] = [:]
    public private(set) var isTesting = false
    public private(set) var lastTestedAt: Date?
    public private(set) var lastPathLabel: String?

    @ObservationIgnored private var activeTask: Task<Void, Never>?
    private static let maxConcurrency = 4

    public init(targets: [SiteProbeTarget] = SiteProbeTarget.defaultTargets) {
        self.targets = targets
        for target in targets {
            states[target.id] = .idle
        }
    }

    public func state(for target: SiteProbeTarget) -> SiteProbeState {
        states[target.id] ?? .idle
    }

    public func targets(in category: SiteProbeCategory) -> [SiteProbeTarget] {
        targets.filter { $0.category == category }
    }

    public func reachableCount(for category: SiteProbeCategory) -> (ok: Int, total: Int) {
        let group = targets(in: category)
        let ok = group.filter { state(for: $0).isSuccess }.count
        return (ok, group.count)
    }

    public func averageLatencyMs(for category: SiteProbeCategory) -> Int? {
        let groupStates = targets(in: category).map { state(for: $0) }
        return SiteProbeEvaluator.averageLatencyMs(for: groupStates)
    }

    public var compactSummary: String? {
        let domStates = targets(in: .domestic).map { state(for: $0) }
        let intlStates = targets(in: .international).map { state(for: $0) }
        let hasAny = (domStates + intlStates).contains {
            if case .idle = $0 { return false }
            if case .testing = $0 { return false }
            return true
        }
        guard hasAny else { return nil }
        let domOk = domStates.filter(\.isSuccess).count
        let intlOk = intlStates.filter(\.isSuccess).count
        return "国内 \(domOk)/\(domStates.count) · 国外 \(intlOk)/\(intlStates.count)"
    }

    public func testAll(pathLabel: String, proxyOverride: SiteProbeProxyOverride? = nil) {
        run(targets: targets, pathLabel: pathLabel, proxyOverride: proxyOverride)
    }

    public func testCategory(_ category: SiteProbeCategory, pathLabel: String, proxyOverride: SiteProbeProxyOverride? = nil) {
        run(targets: targets(in: category), pathLabel: pathLabel, proxyOverride: proxyOverride)
    }

    public func testSingle(_ target: SiteProbeTarget, pathLabel: String, proxyOverride: SiteProbeProxyOverride? = nil) {
        run(targets: [target], pathLabel: pathLabel, proxyOverride: proxyOverride)
    }

    public func cancel() {
        activeTask?.cancel()
        activeTask = nil
        isTesting = false
        for target in targets {
            if case .testing = states[target.id] {
                states[target.id] = .idle
            }
        }
    }

    private func run(targets subset: [SiteProbeTarget], pathLabel: String, proxyOverride: SiteProbeProxyOverride?) {
        activeTask?.cancel()
        guard !subset.isEmpty else { return }
        isTesting = true
        lastPathLabel = pathLabel
        for target in subset {
            states[target.id] = .testing
        }

        activeTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if !Task.isCancelled {
                    self.isTesting = false
                    self.lastTestedAt = Date()
                    self.activeTask = nil
                }
            }
            let concurrency = min(Self.maxConcurrency, subset.count)
            await withTaskGroup(of: (String, SiteProbeState).self) { group in
                var nextIndex = 0
                func submitNext() {
                    guard !Task.isCancelled, nextIndex < subset.count else { return }
                    let target = subset[nextIndex]
                    nextIndex += 1
                    group.addTask {
                        let result = await SiteProbeRunner.probe(target, proxyOverride: proxyOverride)
                        return (target.id, result)
                    }
                }
                for _ in 0..<concurrency {
                    submitNext()
                }
                while let (id, result) = await group.next() {
                    guard !Task.isCancelled else {
                        group.cancelAll()
                        return
                    }
                    self.states[id] = result
                    submitNext()
                }
            }
        }
    }
}
