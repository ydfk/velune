import Foundation

public enum SubscriptionDownloadError: Error, Equatable {
    case invalidURL
    case transport
    case networkError(Int)
    case httpStatus(Int)
    case oversized
    case empty
    case unsafeRedirect
    case secureTransportRequired

    public var isTransportFailure: Bool {
        switch self {
        case .transport, .networkError: return true
        default: return false
        }
    }

    public var isRetryableTransportError: Bool {
        switch self {
        case .transport:
            return true
        case .networkError(let code):
            let retryable: Set<URLError.Code> = [
                .timedOut,
                .networkConnectionLost,
                .cannotConnectToHost,
                .cannotFindHost,
                .dnsLookupFailed,
                .secureConnectionFailed
            ]
            return retryable.contains(URLError.Code(rawValue: code))
        default:
            return false
        }
    }
    public var isRetryableGatewayStatus: Bool {
        switch self {
        case .httpStatus(502), .httpStatus(503), .httpStatus(504):
            return true
        default:
            return false
        }
    }

    public var isRetryableSubscriptionError: Bool {
        isRetryableTransportError || isRetryableGatewayStatus
    }
}

public struct SubscriptionDownloader: SubscriptionFetching, ResourceFetching {
    public static let defaultUserAgent = "clash.meta/1.19.34"
    public static let fallbackUserAgent = "clash-verge/v2.2.3"
    public static let maximumSubscriptionSize = 16 * 1024 * 1024
    fileprivate static let defaultAccept = "*/*"

    private let configuration: @Sendable () -> URLSessionConfiguration
    private let localProxyPort: (@Sendable () async -> Int?)?
    private let retryDelay: Duration

    public init(
        configuration: @escaping @Sendable () -> URLSessionConfiguration = { .ephemeral },
        localProxyPort: (@Sendable () async -> Int?)? = nil,
        retryDelay: Duration = .milliseconds(500)
    ) {
        self.configuration = configuration
        self.localProxyPort = localProxyPort
        self.retryDelay = retryDelay
    }

    public func fetch(_ url: URL, etag: String? = nil) async throws -> DownloadedSubscription {
        guard Self.accepts(url) else { throw SubscriptionDownloadError.invalidURL }
        let isLoopback = Self.isLoopbackHost(url)
        do {
            return try await DownloadRequest(
                url: url,
                etag: etag,
                configuration: configuration(),
                userAgent: Self.defaultUserAgent,
                resourceTimeout: 90
            ).run()
        } catch let error as SubscriptionDownloadError where error.isRetryableSubscriptionError {
            var lastError = error
            var usedDirectFallback = false

            if !isLoopback {
                // 对齐 Clash Verge Rev：默认通路失败后先尝试本机运行中的代理端口，再强制直连绕过系统代理。
                if let port = await localProxyPort?(), (1...65535).contains(port) {
                    try Task.checkCancellation()
                    do {
                        return try await DownloadRequest(
                            url: url,
                            etag: etag,
                            configuration: makeLocalProxyConfiguration(port: port),
                            userAgent: Self.defaultUserAgent,
                            resourceTimeout: 90
                        ).run()
                    } catch let proxyError as SubscriptionDownloadError where proxyError.isRetryableSubscriptionError {
                        lastError = proxyError
                    }
                }
                #if os(macOS)
                try Task.checkCancellation()
                usedDirectFallback = true
                do {
                    return try await DownloadRequest(
                        url: url,
                        etag: etag,
                        configuration: makeDirectConfiguration(),
                        userAgent: Self.defaultUserAgent,
                        resourceTimeout: 90
                    ).run()
                } catch let directError as SubscriptionDownloadError where directError.isRetryableSubscriptionError {
                    lastError = directError
                }
                #endif
            }

            try Task.checkCancellation()
            try await Task.sleep(for: retryDelay)
            try Task.checkCancellation()
            #if os(macOS)
            let retryConfig = usedDirectFallback ? makeDirectConfiguration() : configuration()
            #else
            let retryConfig = configuration()
            #endif
            do {
                return try await DownloadRequest(
                    url: url,
                    etag: etag,
                    configuration: retryConfig,
                    userAgent: Self.fallbackUserAgent,
                    resourceTimeout: 90
                ).run()
            } catch let retryError as SubscriptionDownloadError {
                lastError = retryError
                throw lastError
            }
        }
    }

    public func fetchResource(_ url: URL, headers: [String: [String]], maximumSize: Int) async throws -> Data {
        try await fetchResource(url, headers: headers, maximumSize: maximumSize, requestTimeout: 45, resourceTimeout: 180)
    }

    public func fetchResource(
        _ url: URL,
        headers: [String: [String]],
        maximumSize: Int,
        requestTimeout: TimeInterval,
        resourceTimeout: TimeInterval
    ) async throws -> Data {
        guard Self.accepts(url), maximumSize > 0, maximumSize <= SnapshotResources.maximumFileSize,
              ResourceRequestHeaders.accepts(headers) else { throw SubscriptionDownloadError.invalidURL }
        let safeRequestTimeout = max(5, min(requestTimeout, 120))
        let safeResourceTimeout = max(safeRequestTimeout, min(resourceTimeout, 300))
        do {
            let result = try await DownloadRequest(
                url: url,
                etag: nil,
                configuration: configuration(),
                maximumSize: maximumSize,
                headers: headers,
                userAgent: Self.defaultUserAgent,
                requestTimeout: safeRequestTimeout,
                resourceTimeout: safeResourceTimeout
            ).run()
            guard let content = result.content else { throw SubscriptionDownloadError.empty }
            return content
        } catch let error as SubscriptionDownloadError where error.isRetryableSubscriptionError && !Self.isLoopbackHost(url) {
            if let port = await localProxyPort?(), (1...65535).contains(port) {
                try Task.checkCancellation()
                let result = try await DownloadRequest(
                    url: url,
                    etag: nil,
                    configuration: makeLocalProxyConfiguration(port: port),
                    maximumSize: maximumSize,
                    headers: headers,
                    userAgent: Self.defaultUserAgent,
                    requestTimeout: safeRequestTimeout,
                    resourceTimeout: safeResourceTimeout
                ).run()
                guard let content = result.content else { throw SubscriptionDownloadError.empty }
                return content
            }
            #if os(macOS)
            try Task.checkCancellation()
            let result = try await DownloadRequest(
                url: url,
                etag: nil,
                configuration: makeDirectConfiguration(),
                maximumSize: maximumSize,
                headers: headers,
                userAgent: Self.defaultUserAgent,
                requestTimeout: safeRequestTimeout,
                resourceTimeout: safeResourceTimeout
            ).run()
            guard let content = result.content else { throw SubscriptionDownloadError.empty }
            return content
            #else
            throw error
            #endif
        }
    }

    private func makeDirectConfiguration() -> URLSessionConfiguration {
        let config = configuration()
        #if os(macOS)
        // 显式禁用系统 HTTP/HTTPS/SOCKS 与 PAC 代理，等价 Clash Verge Rev 的 no_proxy()。
        config.connectionProxyDictionary = [
            "HTTPEnable": 0,
            "HTTPSEnable": 0,
            "SOCKSEnable": 0,
            "ProxyAutoConfigEnable": 0,
            "ProxyAutoDiscoveryEnable": 0
        ]
        #endif
        return config
    }

    private func makeLocalProxyConfiguration(port: Int) -> URLSessionConfiguration {
        let config = configuration()
        #if os(macOS)
        config.connectionProxyDictionary = [
            "HTTPEnable": 1,
            "HTTPProxy": "127.0.0.1",
            "HTTPPort": port,
            "HTTPSEnable": 1,
            "HTTPSProxy": "127.0.0.1",
            "HTTPSPort": port,
            "SOCKSEnable": 0,
            "ProxyAutoConfigEnable": 0,
            "ProxyAutoDiscoveryEnable": 0
        ]
        #endif
        return config
    }

    private static func isLoopbackHost(_ url: URL) -> Bool {
        guard let host = url.host?.lowercased() else { return false }
        return host == "127.0.0.1" || host == "localhost" || host == "::1" || host == "[::1]"
    }

    fileprivate static func accepts(_ url: URL) -> Bool {
        ["http", "https"].contains(url.scheme?.lowercased() ?? "") &&
        url.host?.isEmpty == false && url.user == nil && url.password == nil
    }
}

// 委托与任务取消可以并发回调；锁保护完成状态和载荷，continuation 只恢复一次。
private final class DownloadRequest: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let url: URL
    private let etag: String?
    private let configuration: URLSessionConfiguration
    private let maximumSize: Int
    private let headers: [String: [String]]
    private let userAgent: String
    private let requestTimeout: TimeInterval
    private let resourceTimeout: TimeInterval
    private let lock = NSLock()
    private var finished = false
    private var continuation: CheckedContinuation<DownloadedSubscription, any Error>?
    private var session: URLSession?
    private var task: URLSessionDataTask?
    private var response: HTTPURLResponse?
    private var body = Data()

    init(
        url: URL,
        etag: String?,
        configuration: URLSessionConfiguration,
        maximumSize: Int = SubscriptionDownloader.maximumSubscriptionSize,
        headers: [String: [String]] = [:],
        userAgent: String = SubscriptionDownloader.defaultUserAgent,
        requestTimeout: TimeInterval = 45,
        resourceTimeout: TimeInterval = 90
    ) {
        self.url = url
        self.etag = etag
        self.configuration = configuration
        self.maximumSize = maximumSize
        self.headers = headers
        self.userAgent = userAgent
        self.requestTimeout = requestTimeout
        self.resourceTimeout = resourceTimeout
    }

    func run() async throws -> DownloadedSubscription {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let created: URLSessionDataTask? = lock.withLock {
                    guard !finished else {
                        continuation.resume(throwing: CancellationError())
                        return nil
                    }
                    self.continuation = continuation
                    configuration.urlCache = nil
                    configuration.urlCredentialStorage = nil
                    configuration.httpCookieStorage = nil
                    configuration.httpShouldSetCookies = false
                    configuration.timeoutIntervalForRequest = requestTimeout
                    configuration.timeoutIntervalForResource = resourceTimeout
                    var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
                    request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
                    request.setValue(SubscriptionDownloader.defaultAccept, forHTTPHeaderField: "Accept")
                    for (key, values) in headers { request.setValue(values.joined(separator: ", "), forHTTPHeaderField: key) }
                    if let etag, ResourceRequestHeaders.acceptsValue(etag, maximumSize: 4096) { request.setValue(etag, forHTTPHeaderField: "If-None-Match") }
                    let session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
                    self.session = session
                    let task = session.dataTask(with: request)
                    self.task = task
                    return task
                }
                created?.resume()
            }
        } onCancel: {
            self.finish(.failure(CancellationError()))
        }
    }

    private func finish(_ result: Result<DownloadedSubscription, any Error>) {
        let previous = lock.withLock {
            guard !finished else { return (nil, nil) as (CheckedContinuation<DownloadedSubscription, any Error>?, URLSession?) }
            finished = true
            let previous = (continuation, session)
            continuation = nil
            session = nil
            task = nil
            return previous
        }
        previous.1?.invalidateAndCancel()
        previous.0?.resume(with: result)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive response: URLResponse, completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let http = response as? HTTPURLResponse else {
            finish(.failure(SubscriptionDownloadError.transport)); completionHandler(.cancel); return
        }
        guard (200..<300).contains(http.statusCode) || (http.statusCode == 304 && dataTask.currentRequest?.value(forHTTPHeaderField: "If-None-Match") != nil) else {
            finish(.failure(SubscriptionDownloadError.httpStatus(http.statusCode))); completionHandler(.cancel); return
        }
        guard response.expectedContentLength <= Int64(maximumSize) else {
            finish(.failure(SubscriptionDownloadError.oversized)); completionHandler(.cancel); return
        }
        let accepted = lock.withLock {
            guard !finished else { return false }
            self.response = http
            return true
        }
        completionHandler(accepted ? .allow : .cancel)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let overflow = lock.withLock {
            guard !finished else { return false }
            guard data.count <= maximumSize - body.count else { return true }
            body.append(data)
            return false
        }
        if overflow { finish(.failure(SubscriptionDownloadError.oversized)) }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        if let error {
            let failure: SubscriptionDownloadError
            if let urlError = error as? URLError {
                if urlError.code == .appTransportSecurityRequiresSecureConnection {
                    failure = .secureTransportRequired
                } else {
                    // 仅记录脱敏后的 URLError 整数代码，避免泄漏任何地址、路径或凭据。
                    failure = .networkError(urlError.code.rawValue)
                }
            } else {
                failure = .transport
            }
            finish(.failure(failure))
            return
        }
        let result: Result<DownloadedSubscription, any Error> = lock.withLock {
            guard let response else { return .failure(SubscriptionDownloadError.transport) }
            if response.statusCode != 304 && body.isEmpty { return .failure(SubscriptionDownloadError.empty) }
            let receivedETag = response.value(forHTTPHeaderField: "ETag")
            let safeETag = receivedETag.flatMap { ResourceRequestHeaders.acceptsValue($0, maximumSize: 4096) ? $0 : nil }
            let serverInterval = response.value(forHTTPHeaderField: "Profile-Update-Interval")
                .flatMap { Int($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
                .map { min(max($0, 1), 8760) }
            return .success(DownloadedSubscription(
                content: response.statusCode == 304 ? nil : body, etag: safeETag,
                usage: SubscriptionUsage.parse(response.value(forHTTPHeaderField: "Subscription-Userinfo")),
                profileUpdateIntervalHours: serverInterval
            ))
        }
        finish(result)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        guard let target = request.url, SubscriptionDownloader.accepts(target),
              !(response.url?.scheme?.lowercased() == "https" && target.scheme?.lowercased() == "http") else {
            finish(.failure(SubscriptionDownloadError.unsafeRedirect)); completionHandler(nil); return
        }
        // 重新构造 GET，避免跨来源转发认证、Cookie 或订阅的缓存标识。
        var redirected = URLRequest(url: target, cachePolicy: .reloadIgnoringLocalCacheData)
        redirected.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        redirected.setValue(SubscriptionDownloader.defaultAccept, forHTTPHeaderField: "Accept")
        if target.host == url.host, target.scheme == url.scheme, target.port == url.port {
            for (key, values) in headers { redirected.setValue(values.joined(separator: ", "), forHTTPHeaderField: key) }
            if let etag, ResourceRequestHeaders.acceptsValue(etag, maximumSize: 4096) {
                redirected.setValue(etag, forHTTPHeaderField: "If-None-Match")
            }
        }
        completionHandler(redirected)
    }
}
