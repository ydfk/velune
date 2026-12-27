import Foundation
import Observation

public struct LogReadSnapshot: Sendable {
    public let source: ProviderReport
    public let entries: [CoreLogEntry]
    public let page: CoreLogPage
    public let readAt: Date
    public let minimumLevel: CoreLogLevel
}
// 仅保留最近读取的脱敏摘要，不写磁盘、不跨设备同步，也不持有配置原文。
@MainActor public final class LogHistoryCache {
    var snapshot: LogReadSnapshot?
    private var active: ProviderReport?
    public init() {}
    public func bind(_ report: ProviderReport?) {
        let ready = report?.isReady == true ? report : nil
        guard !ProviderReport.sameSession(ready, active) else { return }; active = ready
        if let ready, !ProviderReport.sameSession(ready, snapshot?.source) { snapshot = nil }
    }
    func accepts(_ source: ProviderReport) -> Bool { ProviderReport.sameSession(active, source) }

}
@MainActor @Observable public final class LogController {
    public private(set) var session: ProviderReport?
    public private(set) var snapshot: LogReadSnapshot?
    public private(set) var minimumLevel: CoreLogLevel = .info
    public private(set) var loading = false
    public private(set) var mutating = false
    public private(set) var failure: String?
    public private(set) var lastReadFailed = false
    @ObservationIgnored private let driver: any CoreControlling
    @ObservationIgnored private let cache: LogHistoryCache
    @ObservationIgnored private var generation: UInt64 = 0
    public init(driver: any CoreControlling, cache: LogHistoryCache) {
        self.driver = driver; self.cache = cache; snapshot = cache.snapshot; minimumLevel = cache.snapshot?.minimumLevel ?? .info
    }
    public func bind(_ report: ProviderReport?) {
        let ready = report?.isReady == true ? report : nil
        guard !ProviderReport.sameSession(ready, session) else { return }
        generation &+= 1; session = ready; failure = nil; lastReadFailed = false; loading = false; mutating = false
        if let ready, !ProviderReport.sameSession(ready, snapshot?.source) { snapshot = nil; cache.snapshot = nil; minimumLevel = .info }
    }
    public func suspend() { generation &+= 1; loading = false }
    public func reload() async { await read(before: nil) }
    public func older() async {
        guard !loading, let before = snapshot?.page.nextBefore else { return }; await read(before: before)
    }
    private func read(before: Int64?) async {
        guard let session else { return }
        generation &+= 1; let token = generation, level = minimumLevel
        loading = true; failure = nil
        defer { if generation == token { loading = false } }
        do {
            let request = CoreControlRequest(.logs, limit: 16, logBefore: before, logLevel: level)
            let reply = try await driver.control(request, session: session)
            try Task.checkCancellation()
            guard token == generation, self.session == session, cache.accepts(session) else { return }; try reply.validate(for: request)
            guard let page = reply.logs else { throw TunnelMessageError.invalidMessage }
            var entries = page.items
            if before != nil, let previous = snapshot {
                guard previous.page.streamID == page.streamID, previous.minimumLevel == level else { throw TunnelMessageError.mismatchedSession }
                let earliest = page.latestSequence - Int64(page.retained) + 1
                let retained = previous.entries.filter { $0.sequence >= earliest && $0.sequence > page.clearedThrough }
                let ids = Set(retained.map(\.sequence)); entries = retained + entries.filter { !ids.contains($0.sequence) }
                entries = Array(entries.sorted { $0.sequence > $1.sequence }.prefix(CoreLogPage.maximumRecords))
            }
            let value = LogReadSnapshot(source: session, entries: entries, page: page, readAt: Date(), minimumLevel: level)
            snapshot = value; cache.snapshot = value; lastReadFailed = false
        } catch is CancellationError { return }
        catch { if token == generation { lastReadFailed = true; failure = snapshot == nil ? "未能读取内核摘要，请刷新重试。" : "未能读取摘要，保留上次已读取的记录。" } }
    }
    public func setLevel(_ level: CoreLogLevel) async {
        guard !mutating, let session else { return }
        mutating = true; failure = nil
        defer { if self.session == session { mutating = false } }
        do {
            let request = CoreControlRequest(.setLogLevel, logLevel: level)
            let reply = try await driver.control(request, session: session); try Task.checkCancellation()
            guard self.session == session, cache.accepts(session) else { return }; try reply.validate(for: request)
            minimumLevel = level; await reload()
        } catch is CancellationError { return }
        catch { if self.session == session { failure = "未能更改记录级别，请稍后重试。" } }
    }
    public func clear() async {
        guard !mutating, let session else { return }
        mutating = true; failure = nil
        defer { if self.session == session { mutating = false } }
        do {
            let request = CoreControlRequest(.clearLogs)
            let reply = try await driver.control(request, session: session); try Task.checkCancellation()
            guard self.session == session, cache.accepts(session) else { return }; try reply.validate(for: request)
            generation &+= 1; snapshot = nil; cache.snapshot = nil; await reload()
        } catch is CancellationError { return }
        catch { if self.session == session { failure = "未能清除摘要，请刷新后重试。" } }
    }
}
