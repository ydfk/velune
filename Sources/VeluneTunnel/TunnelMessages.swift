import Foundation

public struct TunnelIdentity: Codable, Equatable, Sendable {
    public let profileID: UUID
    public let revisionID: UUID

    public init(profileID: UUID, revisionID: UUID) {
        self.profileID = profileID
        self.revisionID = revisionID
    }
}

public enum ProviderPhase: String, Codable, Sendable {
    case starting, running, stopping, stopped
}

public struct ProviderReport: Codable, Equatable, Sendable {
    public let phase: ProviderPhase
    public let sessionID: UUID?
    public let identity: TunnelIdentity?
    public let restoration: RoutingRestoration?
    public let memoryFootprintBytes: UInt64?

    public init(phase: ProviderPhase, sessionID: UUID? = nil, identity: TunnelIdentity? = nil,
                restoration: RoutingRestoration? = nil, memoryFootprintBytes: UInt64? = nil) {
        self.phase = phase
        self.sessionID = sessionID
        self.identity = identity
        self.restoration = restoration
        self.memoryFootprintBytes = memoryFootprintBytes
    }

    public var isReady: Bool { phase == .running && sessionID != nil && identity != nil }

    /// 判断两份报告是否属于同一次运行会话（忽略瞬时物理内存采样波动）。
    public func isSameSession(as other: ProviderReport?) -> Bool {
        guard let other else { return false }
        return phase == other.phase
            && sessionID == other.sessionID
            && identity == other.identity
            && restoration == other.restoration
    }

    public static func sameSession(_ lhs: ProviderReport?, _ rhs: ProviderReport?) -> Bool {
        switch (lhs, rhs) {
        case (nil, nil): return true
        case (let left?, let right?): return left.isSameSession(as: right)
        default: return false
        }
    }
}

public struct TunnelRequest: Codable, Equatable, Sendable {
    public enum Command: String, Codable, Sendable { case status, control }
    public let version: Int
    public let id: UUID
    public let command: Command
    public let sessionID: UUID?
    public let identity: TunnelIdentity?
    public let control: CoreControlRequest?

    public init(command: Command = .status, id: UUID = UUID(), sessionID: UUID? = nil, identity: TunnelIdentity? = nil, control: CoreControlRequest? = nil) {
        version = 1
        self.id = id
        self.command = command
        self.sessionID = sessionID; self.identity = identity; self.control = control
    }
}

public enum TunnelReplyFailure: String, Codable, Sendable { case notReady, staleSession, busy }

public struct TunnelReply: Codable, Equatable, Sendable {
    public let version: Int
    public let requestID: UUID
    public let report: ProviderReport
    public let control: CoreControlReply?
    public let failure: TunnelReplyFailure?

    public init(requestID: UUID, report: ProviderReport, control: CoreControlReply? = nil, failure: TunnelReplyFailure? = nil) {
        version = 1
        self.requestID = requestID
        self.report = report
        self.control = control; self.failure = failure
    }
}

public enum TunnelMessageError: Error, Equatable {
    case invalidMessage, oversizedMessage, unsupportedVersion, mismatchedRequest, mismatchedSession
}

public enum TunnelMessageCodec {
    public static let maximumBytes = 16384

    public static func encode(_ request: TunnelRequest) throws -> Data { try encodeValue(request) }
    public static func encode(_ reply: TunnelReply) throws -> Data { try encodeValue(reply) }

    public static func request(from content: Data) throws -> TunnelRequest {
        let request: TunnelRequest = try decode(content)
        guard request.version == 1 else { throw TunnelMessageError.unsupportedVersion }
        switch request.command {
        case .status:
            guard request.sessionID == nil, request.identity == nil, request.control == nil else { throw TunnelMessageError.invalidMessage }
        case .control:
            guard request.sessionID != nil, request.identity != nil, request.control?.isValid == true else { throw TunnelMessageError.invalidMessage }
        }
        return request
    }

    public static func reply(from content: Data, matching request: TunnelRequest) throws -> TunnelReply {
        let reply: TunnelReply = try decode(content)
        guard reply.version == 1 else { throw TunnelMessageError.unsupportedVersion }
        guard reply.requestID == request.id else { throw TunnelMessageError.mismatchedRequest }
        guard reply.report.phase != .running || reply.report.isReady else { throw TunnelMessageError.invalidMessage }
        if request.command == .status {
            guard reply.control == nil, reply.failure == nil else { throw TunnelMessageError.invalidMessage }
        } else if reply.failure == nil {
            guard reply.report.sessionID == request.sessionID, reply.report.identity == request.identity, reply.report.isReady else {
                throw TunnelMessageError.mismatchedSession
            }
            guard reply.control != nil else { throw TunnelMessageError.invalidMessage }
        } else {
            guard reply.control == nil else { throw TunnelMessageError.invalidMessage }
        }
        return reply
    }

    private static func encodeValue<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        let encoded = try encoder.encode(value)
        guard encoded.count <= maximumBytes else { throw TunnelMessageError.oversizedMessage }
        return encoded
    }

    private static func decode<T: Decodable>(_ content: Data) throws -> T {
        guard content.count <= maximumBytes else { throw TunnelMessageError.oversizedMessage }
        do { return try JSONDecoder().decode(T.self, from: content) }
        catch { throw TunnelMessageError.invalidMessage }
    }
}
