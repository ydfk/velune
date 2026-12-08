import Foundation

public enum SubscriptionDownloadError: Error, Equatable {
    case invalidURL
    case transport
    case httpStatus(Int)
    case oversized
    case empty
    case unsafeRedirect
    case secureTransportRequired
}

public struct SubscriptionDownloader: SubscriptionFetching, ResourceFetching {
    private let configuration: @Sendable () -> URLSessionConfiguration

    public init(configuration: @escaping @Sendable () -> URLSessionConfiguration = { .ephemeral }) {
        self.configuration = configuration
    }

    public func fetch(_ url: URL, etag: String? = nil) async throws -> DownloadedSubscription {
        guard Self.accepts(url) else { throw SubscriptionDownloadError.invalidURL }
        return try await DownloadRequest(url: url, etag: etag, configuration: configuration()).run()
    }

    public func fetchResource(_ url: URL, headers: [String: [String]], maximumSize: Int) async throws -> Data {
        guard Self.accepts(url), maximumSize > 0, maximumSize <= SnapshotResources.maximumFileSize,
              ResourceRequestHeaders.accepts(headers) else { throw SubscriptionDownloadError.invalidURL }
        let result = try await DownloadRequest(
            url: url, etag: nil, configuration: configuration(), maximumSize: maximumSize, headers: headers
        ).run()
        guard let content = result.content else { throw SubscriptionDownloadError.empty }
        return content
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
    private let lock = NSLock()
    private var finished = false
    private var continuation: CheckedContinuation<DownloadedSubscription, any Error>?
    private var session: URLSession?
    private var task: URLSessionDataTask?
    private var response: HTTPURLResponse?
    private var body = Data()

    init(url: URL, etag: String?, configuration: URLSessionConfiguration, maximumSize: Int = SnapshotReader.maximumSize, headers: [String: [String]] = [:]) {
        self.url = url
        self.etag = etag
        self.configuration = configuration
        self.maximumSize = maximumSize
        self.headers = headers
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
                    configuration.timeoutIntervalForRequest = 30
                    configuration.timeoutIntervalForResource = 60
                    var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
                    request.setValue("clash.meta/1.19.34 (Velune/0.1)", forHTTPHeaderField: "User-Agent")
                    request.setValue("application/yaml, text/yaml, text/plain, */*", forHTTPHeaderField: "Accept")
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
            let failure: SubscriptionDownloadError = (error as? URLError)?.code == .appTransportSecurityRequiresSecureConnection
                ? .secureTransportRequired : .transport
            finish(.failure(failure))
            return
        }
        let result: Result<DownloadedSubscription, any Error> = lock.withLock {
            guard let response else { return .failure(SubscriptionDownloadError.transport) }
            if response.statusCode != 304 && body.isEmpty { return .failure(SubscriptionDownloadError.empty) }
            let receivedETag = response.value(forHTTPHeaderField: "ETag")
            let safeETag = receivedETag.flatMap { ResourceRequestHeaders.acceptsValue($0, maximumSize: 4096) ? $0 : nil }
            return .success(DownloadedSubscription(
                content: response.statusCode == 304 ? nil : body, etag: safeETag,
                usage: SubscriptionUsage.parse(response.value(forHTTPHeaderField: "Subscription-Userinfo"))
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
        redirected.setValue("clash.meta/1.19.34 (Velune/0.1)", forHTTPHeaderField: "User-Agent")
        redirected.setValue("application/yaml, text/yaml, text/plain, */*", forHTTPHeaderField: "Accept")
        if target.host == url.host, target.scheme == url.scheme, target.port == url.port {
            for (key, values) in headers { redirected.setValue(values.joined(separator: ", "), forHTTPHeaderField: key) }
            if let etag, ResourceRequestHeaders.acceptsValue(etag, maximumSize: 4096) {
                redirected.setValue(etag, forHTTPHeaderField: "If-None-Match")
            }
        }
        completionHandler(redirected)
    }
}
