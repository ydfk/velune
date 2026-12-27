import Foundation

public enum CoreLogLevel: String, Codable, CaseIterable, Sendable {
    case debug, info, warning, error
    public var rank: Int { switch self { case .debug: 0; case .info: 1; case .warning: 2; case .error: 3 } }
    public var title: String { switch self { case .debug: "调试"; case .info: "信息"; case .warning: "警告"; case .error: "错误" } }
}
public enum CoreLogKind: String, Codable, Sendable {
    case runtimeStarting, runtimeReady, runtimeStopping, tcp, udp, dns, rule, provider, sniffer, metadata, other
    public var title: String {
        switch self {
        case .runtimeStarting: "内核运行时开始启动"
        case .runtimeReady: "内核运行时已启动"
        case .runtimeStopping: "内核运行时开始停止"
        case .tcp: "TCP 路由事件"
        case .udp: "UDP 路由事件"
        case .dns: "DNS 事件"
        case .rule: "规则事件"
        case .provider: "资源初始化事件"
        case .sniffer: "嗅探事件"
        case .metadata: "连接资料事件"
        case .other: "其他内核事件"
        }
    }
}
public enum CoreLogReason: String, Codable, Sendable {
    case none, timeout, refused, reset, unreachable, reject, tls, resolve, canceled, authentication, unknown
    public var title: String {
        switch self {
        case .none: "未分类原因"
        case .timeout: "摘要分类：超时"
        case .refused: "摘要分类：连接被拒绝"
        case .reset: "摘要分类：连接被重置或中断"
        case .unreachable: "摘要分类：路由不可达"
        case .reject: "摘要分类：规则拦截"
        case .tls: "摘要分类：TLS 或证书"
        case .resolve: "摘要分类：地址解析"
        case .canceled: "摘要分类：取消"
        case .authentication: "摘要分类：认证"
        case .unknown: "原始详情已隐藏"
        }
    }
}
public struct CoreLogEntry: Codable, Equatable, Identifiable, Sendable {
    public let sequence: Int64
    public let recordedAtMilliseconds: Int64
    public let level: CoreLogLevel
    public let kind: CoreLogKind
    public let reason: CoreLogReason
    public var id: Int64 { sequence }
    public init(sequence: Int64, recordedAtMilliseconds: Int64, level: CoreLogLevel, kind: CoreLogKind, reason: CoreLogReason) {
        self.sequence = sequence; self.recordedAtMilliseconds = recordedAtMilliseconds; self.level = level; self.kind = kind; self.reason = reason
    }
    public var isValid: Bool { sequence > 0 && recordedAtMilliseconds >= 0 && recordedAtMilliseconds <= Int64(Date.distantFuture.timeIntervalSince1970 * 1000) }
}
public struct CoreLogSettings: Codable, Equatable, Sendable {
    public let level: CoreLogLevel
    public init(level: CoreLogLevel) { self.level = level }
}
public struct CoreLogPage: Codable, Equatable, Sendable {
    public static let maximumRecords = 256
    public let streamID: String
    public let items: [CoreLogEntry]
    public let retained: Int
    public let total: Int
    public let latestSequence: Int64
    public let nextBefore: Int64?
    public let evicted: Int64
    public let clearedThrough: Int64
    public let captureLevel: CoreLogLevel
    public init(streamID: String, items: [CoreLogEntry], retained: Int, total: Int, latestSequence: Int64, nextBefore: Int64? = nil,
                evicted: Int64, clearedThrough: Int64, captureLevel: CoreLogLevel) {
        self.streamID = streamID; self.items = items; self.retained = retained; self.total = total; self.latestSequence = latestSequence
        self.nextBefore = nextBefore; self.evicted = evicted; self.clearedThrough = clearedThrough; self.captureLevel = captureLevel
    }
    func validate(for request: CoreControlRequest) throws {
        let ids = items.map(\.sequence), filter = request.command == .clearLogs ? CoreLogLevel.info : request.logLevel ?? .info
        guard CoreConnection.validID(streamID), (0...Self.maximumRecords).contains(retained), total >= items.count, total <= retained,
              latestSequence >= clearedThrough, clearedThrough >= 0, evicted >= 0,
              latestSequence - clearedThrough >= Int64(retained), latestSequence - clearedThrough - Int64(retained) == evicted,
              items.count <= (request.limit ?? 16), items.allSatisfy({ $0.isValid && $0.level.rank >= filter.rank && $0.sequence <= latestSequence && $0.sequence > clearedThrough }),
              Set(ids).count == ids.count, ids == ids.sorted(by: >), ids.allSatisfy({ sequence in request.logBefore.map { sequence < $0 } ?? true }),
              nextBefore == nil || (!items.isEmpty && nextBefore == ids.last) else { throw TunnelMessageError.invalidMessage }
        if request.logBefore == nil {
            guard (nextBefore == nil ? items.count == total : items.count < total) else { throw TunnelMessageError.invalidMessage }
        }
    }
}
