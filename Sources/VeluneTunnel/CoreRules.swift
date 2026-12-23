import Foundation

public enum CoreRuleField: String, Codable, CaseIterable, Sendable {
    case payload, target, scopeName
    public var title: String { switch self { case .payload: "条件"; case .target: "目标策略"; case .scopeName: "规则列表名称" } }
}
public struct CoreRuleScope: Codable, Equatable, Identifiable, Sendable {
    public let id: Int
    public let name: String
    public let ruleCount: Int
    public let truncated: Bool
    public var title: String { id == 0 ? "主规则" : name }
    var isValid: Bool { id >= 0 && ruleCount >= 0 && ruleDisplayValid(name) && (id == 0 ? name.isEmpty && !truncated : !name.isEmpty) }
}
public struct CoreRule: Codable, Equatable, Identifiable, Sendable {
    public let index: Int
    public let type: String
    public let payload: String
    public let target: String
    public let truncated: Bool
    public let subScopeID: Int?
    public let disabled: Bool?
    public let hitCount: UInt64?
    public var id: Int { index }
    public var conditionTitle: String { payload.isEmpty && type == "Match" ? "全部流量" : payload.isEmpty ? "条件未提供" : payload }
    private static let types: Set<String> = ["Domain", "DomainSuffix", "DomainKeyword", "DomainRegex", "DomainWildcard", "GeoSite", "GeoIP", "SrcGeoIP", "IPASN", "SrcIPASN", "IPCIDR", "SrcIPCIDR", "IPSuffix", "SrcIPSuffix", "SrcPort", "DstPort", "InPort", "DSCP", "InUser", "InName", "InType", "ProcessName", "ProcessPath", "ProcessNameRegex", "ProcessPathRegex", "ProcessNameWildcard", "ProcessPathWildcard", "RematchName", "RuleSet", "Network", "Uid", "SubRules", "Match", "AND", "OR", "NOT", "Unknown"]
    var isValid: Bool {
        index >= 0 && Self.types.contains(type) && [payload, target].allSatisfy(ruleDisplayValid) && !target.isEmpty &&
            (type == "SubRules" ? subScopeID.map { $0 > 0 } == true : subScopeID == nil) && (disabled == nil) == (hitCount == nil)
    }
}
private func isAllowedEmojiFormatScalar(_ scalar: Unicode.Scalar) -> Bool {
    scalar.value == 0x200D || scalar.value == 0xFE0E || scalar.value == 0xFE0F
}
private func ruleDisplayValid(_ value: String) -> Bool {
    value.utf8.count <= 256 && !value.unicodeScalars.contains {
        CharacterSet.controlCharacters.contains($0) || ($0.properties.generalCategory == .format && !isAllowedEmojiFormatScalar($0))
    }
}
public struct CoreRuleMatchResult: Codable, Equatable, Sendable {
    public let matched: Bool
    public let mode: String
    public let target: String
    public let scopeID: Int
    public let scopeName: String
    public let ruleIndex: Int
    public let ruleType: String
    public let rulePayload: String
    public let adapter: String
    public let chains: [String]
    public let note: String?
    public init(matched: Bool, mode: String, target: String, scopeID: Int = 0, scopeName: String = "",
                ruleIndex: Int = 0, ruleType: String = "", rulePayload: String = "", adapter: String = "",
                chains: [String] = [], note: String? = nil) {
        self.matched = matched; self.mode = mode; self.target = target; self.scopeID = scopeID
        self.scopeName = scopeName; self.ruleIndex = ruleIndex; self.ruleType = ruleType
        self.rulePayload = rulePayload; self.adapter = adapter; self.chains = chains; self.note = note
    }
    var isValid: Bool {
        scopeID >= 0 && ruleIndex >= 0 && chains.count <= 8 &&
            [target, scopeName, ruleType, rulePayload, adapter].allSatisfy(ruleDisplayValid) &&
            chains.allSatisfy(ruleDisplayValid)
    }
}
private func validateRulePagination(offset: Int, count: Int, total: Int, next: Int?, limit: Int) throws {
    guard offset >= 0, total >= offset, count <= total - offset, count <= limit,
          next == nil ? count == total - offset : count > 0 && next == offset + count && count < total - offset else { throw TunnelMessageError.invalidMessage }
}
public struct CoreRuleScopePage: Codable, Equatable, Sendable {
    public let items: [CoreRuleScope]
    public let total: Int
    public let scopeTotal: Int
    public let nextOffset: Int?
    func validate(for request: CoreControlRequest) throws {
        try validateRulePagination(offset: request.offset ?? 0, count: items.count, total: total, next: nextOffset, limit: request.limit ?? 16)
        let ids = items.map(\.id)
        guard total >= 1, scopeTotal >= total, items.allSatisfy({ $0.isValid && $0.id < scopeTotal }), Set(ids).count == ids.count,
              ids == ids.sorted(), request.offset ?? 0 != 0 || ids.first == 0 else { throw TunnelMessageError.invalidMessage }
    }
}
public struct CoreRulePage: Codable, Equatable, Sendable {
    public let scope: CoreRuleScope
    public let items: [CoreRule]
    public let total: Int
    public let mode: ProxyMode
    public let nextOffset: Int?
    func validate(for request: CoreControlRequest) throws {
        try validateRulePagination(offset: request.offset ?? 0, count: items.count, total: total, next: nextOffset, limit: request.limit ?? 16)
        let ids = items.map(\.index)
        guard scope.isValid, scope.id == request.ruleScope ?? 0, total <= scope.ruleCount,
              items.allSatisfy({ $0.isValid && $0.index < scope.ruleCount }), Set(ids).count == ids.count, ids == ids.sorted() else { throw TunnelMessageError.invalidMessage }
    }
}
public struct CoreRuleTextPage: Codable, Equatable, Sendable {
    public let scopeID: Int
    public let ruleIndex: Int?
    public let field: CoreRuleField
    public let offset: Int
    public let totalBytes: Int
    public let text: String
    public let nextOffset: Int?
    public var displayText: String {
        text.unicodeScalars.map { scalar in
            if CharacterSet.controlCharacters.contains(scalar) || scalar.properties.generalCategory == .format { return "\\u{\(String(scalar.value, radix: 16))}" }
            return String(scalar)
        }.joined()
    }
    func validate(for request: CoreControlRequest) throws {
        let count = text.utf8.count
        guard scopeID == request.ruleScope ?? 0, ruleIndex == request.ruleIndex, field == request.ruleField,
              offset == request.offset ?? 0, offset >= 0, totalBytes >= offset, count <= 1024, count <= totalBytes - offset,
              nextOffset == nil ? count == totalBytes - offset : count > 0 && nextOffset == offset + count && count < totalBytes - offset else { throw TunnelMessageError.invalidMessage }
    }
}
