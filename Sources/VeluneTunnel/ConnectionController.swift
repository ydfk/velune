import Foundation
import Observation

@MainActor @Observable public final class ConnectionController {
    public private(set) var session: ProviderReport?
    public private(set) var items: [CoreConnection] = []
    public private(set) var page: CoreConnectionPage?
    public private(set) var readAt: Date?
    public private(set) var loading = false
    public private(set) var mutating = false
    public private(set) var failure: String?
    @ObservationIgnored private let driver: any CoreControlling
    @ObservationIgnored private var generation: UInt64 = 0
    @ObservationIgnored private var search = ""
    public init(driver: any CoreControlling) { self.driver = driver }
    public func bind(_ report: ProviderReport?) {
        let ready = report?.isReady == true ? report : nil
        guard !ProviderReport.sameSession(session, ready) else { return }
        generation &+= 1; session = ready; items = []; page = nil; readAt = nil; failure = nil; loading = false; mutating = false
    }
    public func suspend() { generation &+= 1; loading = false }
    public func reload(query: String = "") async {
        generation &+= 1; search = query
        guard let session else { return }
        let token = generation
        loading = true; failure = nil
        defer { if generation == token { loading = false } }
        do {
            let result = try await read(session: session, query: query, cursor: nil)
            guard generation == token, self.session == session else { return }
            items = result.items; page = result; readAt = Date()
        } catch is CancellationError { return }
        catch { if generation == token { failure = Self.message(error) } }
    }
    public func loadMore() async {
        guard !loading, let session, let cursor = page?.nextCursor else { return }
        let token = generation
        loading = true; failure = nil
        defer { if generation == token { loading = false } }
        do {
            let result = try await read(session: session, query: search, cursor: cursor)
            guard generation == token, self.session == session else { return }
            let existing = Set(items.map(\.id))
            items += result.items.filter { !existing.contains($0.id) }; page = result; readAt = Date()
        } catch is CancellationError { return }
        catch { if generation == token { failure = Self.message(error) } }
    }
    public func close(_ id: String, expectedSession: ProviderReport) async -> Bool {
        guard !mutating, let session, ProviderReport.sameSession(session, expectedSession) else { return false }
        mutating = true; failure = nil
        defer { if self.session == session { mutating = false } }
        do {
            let request = CoreControlRequest(.closeConnection, connectionID: id)
            let reply = try await driver.control(request, session: session)
            try Task.checkCancellation()
            guard self.session == session else { return false }
            try reply.validate(for: request)
            generation &+= 1; loading = false; items.removeAll { $0.id == id }; page = nil
            return true
        } catch is CancellationError { return false }
        catch { if self.session == session { failure = Self.message(error) }; return false }
    }
    private func read(session: ProviderReport, query: String, cursor: String?) async throws -> CoreConnectionPage {
        let request = CoreControlRequest(.connections, query: query, limit: 16, connectionCursor: cursor)
        let reply = try await driver.control(request, session: session)
        try Task.checkCancellation()
        guard self.session == session else { throw CancellationError() }
        try reply.validate(for: request)
        guard let page = reply.connections else { throw TunnelMessageError.invalidMessage }
        return page
    }
    nonisolated public static func message(_ error: any Error) -> String {
        switch error as? CoreControlFailure {
        case .notRunning: "运行会话已结束，请重新连接后刷新。"
        case .notFound: "此连接已经结束，请刷新列表。"
        case .busy: "内核正在处理其他操作，请稍后重试。"
        case .invalidRequest: "搜索内容过长或请求无效，请缩短后重试。"
        case .tooLarge: "连接资料超过读取限制，请缩小搜索范围。"
        default: "无法确认连接状态，请刷新后重试。"
        }
    }
}

/// 仅保留计数器，不保留连接地址。每个可见的会话使用独立的采样器。
public struct ActivitySample: Equatable, Sendable {
    public let count: Int
    public let upload: Int64
    public let download: Int64
    public let upRate: Int64?
    public let downRate: Int64?
    public let memoryBytes: UInt64?
    private let uptime: TimeInterval

    public init(page: CoreConnectionPage, uptime: TimeInterval, previous: ActivitySample?) {
        self.uptime = uptime
        count = page.activeTotal
        upload = page.upload
        download = page.download
        memoryBytes = page.memoryBytes
        guard let previous, uptime - previous.uptime >= 0.5, uptime - previous.uptime <= 10,
              page.upload >= previous.upload, page.download >= previous.download else {
            upRate = nil
            downRate = nil
            return
        }
        let elapsed = uptime - previous.uptime
        func rate(_ delta: Int64) -> Int64 {
            let value = Double(delta) / elapsed
            return value >= Double(Int64.max) ? .max : Int64(value)
        }
        upRate = rate(page.upload - previous.upload)
        downRate = rate(page.download - previous.download)
    }
}
