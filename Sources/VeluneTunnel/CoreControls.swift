import Foundation

public enum ProxyMode: String, Codable, CaseIterable, Sendable {
    case rule, global, direct
}

public struct CoreControlRequest: Codable, Equatable, Sendable {
    public enum Command: String, Codable, Sendable { case ruleScopes, rules, ruleMatch, ruleText, groups, members, select, mode, setMode, delay, connections, closeConnection, logs, setLogLevel, clearLogs }
    public var ruleScope: Int?
    public var ruleIndex: Int?
    public var ruleField: CoreRuleField?
    public let command: Command
    public var logBefore: Int64?
    public var logLevel: CoreLogLevel?
    public var connectionID: String?
    public var connectionCursor: String?
    public var group: String?
    public var node: String?
    public var mode: ProxyMode?
    public var query: String?
    public var queryRegex: Bool?
    public var matchTarget: String?
    public var matchNetwork: String?
    public var offset: Int?
    public var limit: Int?
    public var url: String?
    public var timeoutMilliseconds: Int?

    public init(_ command: Command, group: String? = nil, node: String? = nil, mode: ProxyMode? = nil,
                query: String? = nil, queryRegex: Bool? = nil, matchTarget: String? = nil, matchNetwork: String? = nil,
                offset: Int? = nil, limit: Int? = nil, url: String? = nil,
                timeoutMilliseconds: Int? = nil, connectionID: String? = nil, connectionCursor: String? = nil, logBefore: Int64? = nil, logLevel: CoreLogLevel? = nil, ruleScope: Int? = nil, ruleIndex: Int? = nil, ruleField: CoreRuleField? = nil) {
        self.ruleScope = ruleScope; self.ruleIndex = ruleIndex; self.ruleField = ruleField
        self.logBefore = logBefore; self.logLevel = logLevel
        self.connectionID = connectionID; self.connectionCursor = connectionCursor
        self.command = command; self.group = group; self.node = node; self.mode = mode
        self.query = query; self.queryRegex = queryRegex; self.matchTarget = matchTarget; self.matchNetwork = matchNetwork
        self.offset = offset; self.limit = limit; self.url = url
        self.timeoutMilliseconds = timeoutMilliseconds
    }

    public var isValid: Bool {
        guard (offset ?? 0) >= 0, (1...32).contains(limit ?? 16), (query?.utf8.count ?? 0) <= 128,
              [group, node].compactMap({ $0 }).allSatisfy({ !$0.isEmpty && $0.utf8.count <= 512 && !$0.utf8.contains(where: { $0 == 0 || $0 == 10 || $0 == 13 }) }),
              (url?.utf8.count ?? 0) <= 4096 else { return false }
        switch command {
        case .ruleScopes: return true
        case .rules: return (ruleScope ?? 0) >= 0
        case .ruleMatch:
            let trimmed = matchTarget?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return !trimmed.isEmpty && (matchTarget?.utf8.count ?? 0) <= 256 && (matchNetwork == nil || matchNetwork == "" || matchNetwork == "tcp" || matchNetwork == "udp")
        case .ruleText:
            return (ruleScope ?? 0) >= 0 && (ruleField == .scopeName ? ruleIndex == nil : (ruleField == .payload || ruleField == .target) && ruleIndex.map { $0 >= 0 } == true)
        case .logs: return logBefore.map { $0 > 0 } ?? true
        case .setLogLevel: return logLevel != nil
        case .clearLogs: return true
        case .connections: return connectionCursor.map(CoreConnection.validID) ?? true
        case .closeConnection: return connectionID.map(CoreConnection.validID) == true
        case .groups, .mode: return true
        case .members: return group != nil
        case .select: return group != nil && node != nil
        case .setMode: return mode != nil
        case .delay: return group != nil && node != nil && (100...10000).contains(timeoutMilliseconds ?? 5000)
        }
    }
}

public struct ProxyGroupSummary: Codable, Equatable, Identifiable, Sendable {
    public let name: String
    public let type: String
    public let selected: String
    public let selectable: Bool
    public let hidden: Bool
    public let memberCount: Int
    public let icon: String?
    public var id: String { name }

    public init(name: String, type: String, selected: String, selectable: Bool, hidden: Bool = false, memberCount: Int, icon: String? = nil) {
        self.name = name; self.type = type; self.selected = selected; self.selectable = selectable
        self.hidden = hidden; self.memberCount = memberCount; self.icon = icon
    }
}

public struct ProxyMemberSummary: Codable, Equatable, Sendable {
    public let name: String
    public let type: String
    public let isGroup: Bool
    public let supportsUDP: Bool

    public init(name: String, type: String, isGroup: Bool = false, supportsUDP: Bool = true) {
        self.name = name; self.type = type; self.isGroup = isGroup; self.supportsUDP = supportsUDP
    }
}

public struct ProxyGroupPage: Codable, Equatable, Sendable {
    public let items: [ProxyGroupSummary]
    public let total: Int
    public let nextOffset: Int?

    public init(items: [ProxyGroupSummary], total: Int, nextOffset: Int? = nil) {
        self.items = items; self.total = total; self.nextOffset = nextOffset
    }
}

public struct ProxyMemberPage: Codable, Equatable, Sendable {
    public let group: ProxyGroupSummary
    public let items: [ProxyMemberSummary]
    public let total: Int
    public let nextOffset: Int?

    public init(group: ProxyGroupSummary, items: [ProxyMemberSummary], total: Int, nextOffset: Int? = nil) {
        self.group = group; self.items = items; self.total = total; self.nextOffset = nextOffset
    }
}

public struct ProxyMeasurement: Codable, Equatable, Sendable {
    public let node: String
    public let durationMilliseconds: UInt16
    public init(node: String, durationMilliseconds: UInt16) { self.node = node; self.durationMilliseconds = durationMilliseconds }
}

public enum CoreControlFailure: String, Error, Codable, Sendable {
    case invalidRequest, notRunning, notFound, notSelectable, busy, timeout, testFailed, tooLarge, operationFailed
}

public struct CoreControlReply: Codable, Equatable, Sendable {
    public let ruleScopes: CoreRuleScopePage?
    public let rules: CoreRulePage?
    public let ruleMatch: CoreRuleMatchResult?
    public let ruleText: CoreRuleTextPage?
    public let logs: CoreLogPage?
    public let logSettings: CoreLogSettings?
    public let connections: CoreConnectionPage?
    public let closedConnectionID: String?
    public let error: CoreControlFailure?
    public let mode: ProxyMode?
    public let groups: ProxyGroupPage?
    public let members: ProxyMemberPage?
    public let selection: ProxyGroupSummary?
    public let measurement: ProxyMeasurement?
    public let persistence: RoutingPersistence?

    public init(error: CoreControlFailure? = nil, mode: ProxyMode? = nil, groups: ProxyGroupPage? = nil,
                members: ProxyMemberPage? = nil, selection: ProxyGroupSummary? = nil, measurement: ProxyMeasurement? = nil,
                persistence: RoutingPersistence? = nil, connections: CoreConnectionPage? = nil, closedConnectionID: String? = nil, logs: CoreLogPage? = nil, logSettings: CoreLogSettings? = nil, ruleScopes: CoreRuleScopePage? = nil, rules: CoreRulePage? = nil, ruleMatch: CoreRuleMatchResult? = nil, ruleText: CoreRuleTextPage? = nil) {
        self.ruleScopes = ruleScopes; self.rules = rules; self.ruleMatch = ruleMatch; self.ruleText = ruleText
        self.logs = logs; self.logSettings = logSettings
        self.connections = connections; self.closedConnectionID = closedConnectionID
        self.error = error; self.mode = mode; self.groups = groups; self.members = members
        self.selection = selection; self.measurement = measurement; self.persistence = persistence
    }

    public func validate(for request: CoreControlRequest) throws {
        let count = [ruleScopes != nil, rules != nil, ruleMatch != nil, ruleText != nil, mode != nil, groups != nil, members != nil, selection != nil, measurement != nil, connections != nil, closedConnectionID != nil, logs != nil, logSettings != nil].filter({ $0 }).count
        if let error {
            guard count == 0, persistence == nil else { throw TunnelMessageError.invalidMessage }
            throw error
        }
        guard count == 1, persistence == nil || request.command == .select || request.command == .setMode else { throw TunnelMessageError.invalidMessage }
        switch request.command {
        case .ruleScopes:
            guard let ruleScopes else { throw TunnelMessageError.invalidMessage }; try ruleScopes.validate(for: request)
        case .rules:
            guard let rules else { throw TunnelMessageError.invalidMessage }; try rules.validate(for: request)
        case .ruleMatch:
            guard let ruleMatch, ruleMatch.isValid else { throw TunnelMessageError.invalidMessage }
        case .ruleText:
            guard let ruleText else { throw TunnelMessageError.invalidMessage }; try ruleText.validate(for: request)
        case .logs, .clearLogs:
            guard let logs else { throw TunnelMessageError.invalidMessage }; try logs.validate(for: request)
        case .setLogLevel:
            guard logSettings?.level == request.logLevel, logSettings != nil else { throw TunnelMessageError.invalidMessage }
        case .connections:
            guard let connections else { throw TunnelMessageError.invalidMessage }; try connections.validate(for: request)
        case .closeConnection:
            guard closedConnectionID == request.connectionID, closedConnectionID != nil else { throw TunnelMessageError.invalidMessage }
        case .mode, .setMode:
            guard mode != nil, request.command != .setMode || mode == request.mode else { throw TunnelMessageError.invalidMessage }
        case .groups:
            guard let groups else { throw TunnelMessageError.invalidMessage }
            try Self.validatePage(total: groups.total, count: groups.items.count, next: groups.nextOffset, request: request)
        case .members:
            guard let members, members.group.name == request.group else { throw TunnelMessageError.invalidMessage }
            try Self.validatePage(total: members.total, count: members.items.count, next: members.nextOffset, request: request)
        case .select:
            guard selection?.name == request.group, selection?.selected == request.node, selection?.selectable == true else { throw TunnelMessageError.invalidMessage }
        case .delay:
            guard measurement?.node == request.node else { throw TunnelMessageError.invalidMessage }
        }
    }

    private static func validatePage(total: Int, count: Int, next: Int?, request: CoreControlRequest) throws {
        let offset = request.offset ?? 0
        guard total >= offset, count <= (request.limit ?? 16), count <= total - offset else { throw TunnelMessageError.invalidMessage }
        if let next {
            guard count > 0, next == offset + count, next < total else { throw TunnelMessageError.invalidMessage }
        } else if count != total - offset { throw TunnelMessageError.invalidMessage }
    }
}

public enum CoreControlCodec {
    public static let maximumBytes = 12288

    public static func encode(_ request: CoreControlRequest) throws -> Data {
        guard request.isValid else { throw CoreControlFailure.invalidRequest }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        let encoded = try encoder.encode(request)
        guard encoded.count <= maximumBytes else { throw TunnelMessageError.oversizedMessage }
        return encoded
    }

    public static func reply(from content: Data, matching request: CoreControlRequest) throws -> CoreControlReply {
        guard content.count <= maximumBytes else { throw TunnelMessageError.oversizedMessage }
        let reply: CoreControlReply
        do { reply = try JSONDecoder().decode(CoreControlReply.self, from: content) }
        catch { throw TunnelMessageError.invalidMessage }
        try reply.validate(for: request)
        return reply
    }
}
