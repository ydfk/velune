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

    public init(phase: ProviderPhase, sessionID: UUID? = nil, identity: TunnelIdentity? = nil) {
        self.phase = phase
        self.sessionID = sessionID
        self.identity = identity
    }

    public var isReady: Bool { phase == .running && sessionID != nil && identity != nil }
}

public struct TunnelRequest: Codable, Equatable, Sendable {
    public enum Command: String, Codable, Sendable { case status }
    public let version: Int
    public let id: UUID
    public let command: Command

    public init(command: Command = .status, id: UUID = UUID()) {
        version = 1
        self.id = id
        self.command = command
    }
}

public struct TunnelReply: Codable, Equatable, Sendable {
    public let version: Int
    public let requestID: UUID
    public let report: ProviderReport

    public init(requestID: UUID, report: ProviderReport) {
        version = 1
        self.requestID = requestID
        self.report = report
    }
}

public enum TunnelMessageError: Error, Equatable {
    case invalidMessage, oversizedMessage, unsupportedVersion, mismatchedRequest
}

public enum TunnelMessageCodec {
    public static let maximumBytes = 16384

    public static func encode(_ request: TunnelRequest) throws -> Data { try encodeValue(request) }
    public static func encode(_ reply: TunnelReply) throws -> Data { try encodeValue(reply) }

    public static func request(from content: Data) throws -> TunnelRequest {
        let request: TunnelRequest = try decode(content)
        guard request.version == 1 else { throw TunnelMessageError.unsupportedVersion }
        return request
    }

    public static func reply(from content: Data, matching request: TunnelRequest) throws -> TunnelReply {
        let reply: TunnelReply = try decode(content)
        guard reply.version == 1 else { throw TunnelMessageError.unsupportedVersion }
        guard reply.requestID == request.id else { throw TunnelMessageError.mismatchedRequest }
        guard reply.report.phase != .running || reply.report.isReady else { throw TunnelMessageError.invalidMessage }
        return reply
    }

    private static func encodeValue<T: Encodable>(_ value: T) throws -> Data {
        let encoded = try JSONEncoder().encode(value)
        guard encoded.count <= maximumBytes else { throw TunnelMessageError.oversizedMessage }
        return encoded
    }

    private static func decode<T: Decodable>(_ content: Data) throws -> T {
        guard content.count <= maximumBytes else { throw TunnelMessageError.oversizedMessage }
        do { return try JSONDecoder().decode(T.self, from: content) }
        catch { throw TunnelMessageError.invalidMessage }
    }
}
