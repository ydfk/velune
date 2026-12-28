import Foundation
import Observation

@MainActor public protocol CoreControlling: AnyObject {
    func control(_ request: CoreControlRequest, session: ProviderReport) async throws -> CoreControlReply
}

@MainActor @Observable public final class NodeController {
    public private(set) var session: ProviderReport?
    public private(set) var groups: [ProxyGroupSummary] = []
    public private(set) var mode: ProxyMode?
    public private(set) var nextGroupsOffset: Int?
    public private(set) var loading = false
    public private(set) var mutating = false
    public private(set) var failure: String?
    public private(set) var persistenceNotice: String?
    public var restorationNotice: String? { session?.restoration?.notice }
    /// 自定义延迟测速地址；为 nil 时使用内核默认 HTTP 204 探针。
    public var delayTestURL: String? = nil
    /// 自定义延迟测速超时（毫秒），自动收敛到 500–10000 范围。
    public var delayTestTimeoutMilliseconds: Int = 5000 {
        didSet {
            let clamped = min(max(delayTestTimeoutMilliseconds, 500), 10000)
            if delayTestTimeoutMilliseconds != clamped {
                delayTestTimeoutMilliseconds = clamped
            }
        }
    }

    @ObservationIgnored private let driver: any CoreControlling
    @ObservationIgnored private var generation: UInt64 = 0
    @ObservationIgnored private var search = ""

    public init(driver: any CoreControlling) { self.driver = driver }

    public func bind(_ report: ProviderReport?) {
        let valid = report?.isReady == true ? report : nil
        guard !ProviderReport.sameSession(valid, session) else { return }
        generation &+= 1
        session = valid; groups = []; mode = nil; nextGroupsOffset = nil
        loading = false; mutating = false; failure = nil; persistenceNotice = nil
    }

    public func reload(query: String = "") async {
        generation &+= 1
        let token = generation
        search = query
        guard let session else { groups = []; mode = nil; return }
        loading = true; failure = nil
        defer { if token == generation { loading = false } }
        do {
            let reply = try await driver.control(CoreControlRequest(.groups, query: query, offset: 0, limit: 16), session: session)
            guard token == generation, self.session == session else { return }
            try reply.validate(for: CoreControlRequest(.groups, query: query, offset: 0, limit: 16))
            groups = reply.groups?.items ?? []
            nextGroupsOffset = reply.groups?.nextOffset
            let modeReply = try await driver.control(CoreControlRequest(.mode), session: session)
            guard token == generation, self.session == session else { return }
            try modeReply.validate(for: CoreControlRequest(.mode))
            mode = modeReply.mode
            // 仅在全局模式下将 GLOBAL 置顶；规则与直连模式严格保留配置文件原始顺序。
            guard query.isEmpty, mode == .global else { return }
            if let index = groups.firstIndex(where: { $0.name == "GLOBAL" }) {
                let global = groups.remove(at: index)
                groups.insert(global, at: 0)
            } else if nextGroupsOffset != nil {
                let request = CoreControlRequest(.groups, query: "GLOBAL", offset: 0, limit: 16)
                let matches = try await driver.control(request, session: session)
                guard token == generation, self.session == session else { return }
                try matches.validate(for: request)
                if let global = matches.groups?.items.first(where: { $0.name == "GLOBAL" }) {
                    groups.insert(global, at: 0)
                }
            }
        } catch is CancellationError {
            return
        } catch {
            if token == generation { failure = Self.message(error) }
        }
    }

    /// 默认连续分页加载全部策略组（上限 256 组），用于避免用户手动反复点击「载入更多策略组」。
    public func reloadAll(query: String = "") async {
        generation &+= 1
        let token = generation
        search = query
        guard let session else { groups = []; mode = nil; nextGroupsOffset = nil; return }
        loading = true; failure = nil
        defer { if token == generation { loading = false } }
        do {
            var collected: [ProxyGroupSummary] = []
            var seen = Set<String>()
            var offset = 0
            var next: Int?
            while collected.count < 256 {
                let request = CoreControlRequest(.groups, query: query, offset: offset, limit: 32)
                let reply = try await driver.control(request, session: session)
                guard token == generation, self.session == session else { return }
                try reply.validate(for: request)
                for item in reply.groups?.items ?? [] where seen.insert(item.name).inserted {
                    collected.append(item)
                }
                next = reply.groups?.nextOffset
                if let nextOffset = next {
                    offset = nextOffset
                } else {
                    break
                }
            }
            let modeReply = try await driver.control(CoreControlRequest(.mode), session: session)
            guard token == generation, self.session == session else { return }
            try modeReply.validate(for: CoreControlRequest(.mode))
            mode = modeReply.mode
            if query.isEmpty, mode == .global, let index = collected.firstIndex(where: { $0.name == "GLOBAL" }) {
                let global = collected.remove(at: index)
                collected.insert(global, at: 0)
            }
            groups = collected
            nextGroupsOffset = next
        } catch is CancellationError {
            return
        } catch {
            if token == generation { failure = Self.message(error) }
        }
    }

    public func loadMoreGroups() async {
        guard !loading, let offset = nextGroupsOffset, let session else { return }
        let token = generation
        loading = true
        defer { if token == generation { loading = false } }
        do {
            let request = CoreControlRequest(.groups, query: search, offset: offset, limit: 16)
            let reply = try await driver.control(request, session: session)
            guard token == generation, self.session == session else { return }
            try reply.validate(for: request)
            let loaded = Set(groups.map(\.name))
            groups += (reply.groups?.items ?? []).filter { !loaded.contains($0.name) }
            nextGroupsOffset = reply.groups?.nextOffset
        } catch {
            if token == generation { failure = Self.message(error) }
        }
    }

    public func members(of group: String, query: String = "", offset: Int = 0) async throws -> ProxyMemberPage {
        let request = CoreControlRequest(.members, group: group, query: query, offset: offset, limit: 16)
        let reply = try await execute(request)
        guard let page = reply.members else { throw TunnelMessageError.invalidMessage }
        return page
    }

    public func select(group: String, node: String) async throws -> ProxyGroupSummary {
        guard !mutating else { throw CoreControlFailure.busy }
        let current = session
        mutating = true
        defer { if session == current { mutating = false } }
        let reply = try await execute(CoreControlRequest(.select, group: group, node: node))
        guard session == current else { throw CancellationError() }
        guard let summary = reply.selection else { throw TunnelMessageError.invalidMessage }
        updatePersistenceNotice(reply)
        if let index = groups.firstIndex(where: { $0.name == group }) { groups[index] = summary }
        return summary
    }

    public func setMode(_ requested: ProxyMode) async {
        guard !mutating else { return }
        let current = session
        mutating = true; failure = nil
        defer { if session == current { mutating = false } }
        do {
            let previousMode = mode
            let reply = try await execute(CoreControlRequest(.setMode, mode: requested))
            guard session == current else { return }
            mode = reply.mode
            updatePersistenceNotice(reply)
            if (previousMode == .global) != (reply.mode == .global) {
                mutating = false
                await reloadAll(query: search)
            }
        }
        catch is CancellationError { return }
        catch { if session == current { failure = Self.message(error) } }
    }

    public func measure(group: String, node: String) async throws -> ProxyMeasurement {
        let clampedTimeout = min(max(delayTestTimeoutMilliseconds, 500), 10000)
        let trimmedURL = delayTestURL?.trimmingCharacters(in: .whitespacesAndNewlines)
        let requestURL = (trimmedURL?.isEmpty == false) ? trimmedURL : nil
        let request = CoreControlRequest(.delay, group: group, node: node, url: requestURL, timeoutMilliseconds: clampedTimeout)
        var attempts = 0
        while true {
            do {
                let reply = try await execute(request)
                guard let result = reply.measurement else { throw TunnelMessageError.invalidMessage }
                return result
            } catch CoreControlFailure.busy where attempts < 2 {
                attempts += 1
                try await Task.sleep(for: .milliseconds(250))
            }
        }
    }

    private func updatePersistenceNotice(_ reply: CoreControlReply) {
        persistenceNotice = reply.persistence == .unavailable ? "当前切换已生效，但无法保存本机记录；重新连接后可能恢复原选择。" : nil
    }

    private func execute(_ request: CoreControlRequest) async throws -> CoreControlReply {
        guard let session else { throw CoreControlFailure.notRunning }
        let reply = try await driver.control(request, session: session)
        try Task.checkCancellation()
        guard self.session == session else { throw CancellationError() }
        try reply.validate(for: request)
        return reply
    }

    nonisolated public static func message(_ error: any Error) -> String {
        if let error = error as? CoreControlFailure {
            switch error {
            case .operationFailed: return "操作未完成，请刷新后重试。"
            case .busy: return "测试或切换仍在进行，请稍候。"
            case .timeout: return "延迟测试超时。"
            case .testFailed: return "测试未成功，请检查节点与网络。"
            case .notSelectable: return "此策略组由内核自动选择。"
            case .notFound: return "节点或策略组已不可用，请刷新。"
            case .notRunning: return "连接后可查看并切换运行中的节点。"
            case .tooLarge: return "资料超过单次读取限制，请缩小范围。"
            case .invalidRequest: return "请求参数无效，请刷新后重试。"
            }
        }
        return "无法确认内核状态，请刷新或重新连接。"
    }
}
