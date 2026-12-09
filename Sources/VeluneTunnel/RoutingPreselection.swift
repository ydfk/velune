import CryptoKit
import Foundation

public struct RoutingPreparationIdentity: Codable, Equatable, Sendable {
    public let sourceRevisionID: UUID
    public let yamlDigest: String

    public init(sourceRevisionID: UUID, yaml: Data) {
        self.sourceRevisionID = sourceRevisionID
        yamlDigest = SHA256.hash(data: yaml).map { String(format: "%02x", $0) }.joined()
    }
    var isValid: Bool {
        yamlDigest.utf8.count == 64 && yamlDigest.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
}

public struct RoutingNodeChoice: Codable, Equatable, Sendable {
    public let node: String
    public let nodeType: String
    public let groupType: String
    public init(node: String, nodeType: String, groupType: String) {
        self.node = node; self.nodeType = nodeType; self.groupType = groupType
    }
    var isValid: Bool {
        CoreControlRequest(.select, group: groupType, node: node).isValid &&
            CoreControlRequest(.members, group: nodeType).isValid &&
            nodeType.utf8.count <= 128 && groupType.utf8.count <= 128
    }
}

public struct PendingRoutingIntent: Codable, Equatable, Identifiable, Sendable {
    public var id: UUID
    public let preparation: RoutingPreparationIdentity
    public var selections: [String: RoutingNodeChoice]
    public var mode: ProxyMode?

    public init(preparation: RoutingPreparationIdentity, selections: [String: RoutingNodeChoice] = [:], mode: ProxyMode? = nil) {
        id = UUID(); self.preparation = preparation; self.selections = selections; self.mode = mode
    }
    var isValid: Bool {
        preparation.isValid && selections.count <= 1024 && selections.allSatisfy {
            CoreControlRequest(.members, group: $0.key).isValid && $0.value.isValid
        }
    }
    var isEmpty: Bool { selections.isEmpty && mode == nil }
}

public struct PreselectionRestoration: Codable, Equatable, Sendable {
    public let appliedChoices: Int
    public let remainingChoices: Int
    public let modeApplied: Bool
    public let stale: Bool
    public init(appliedChoices: Int = 0, remainingChoices: Int = 0, modeApplied: Bool = false, stale: Bool = false) {
        self.appliedChoices = appliedChoices; self.remainingChoices = remainingChoices
        self.modeApplied = modeApplied; self.stale = stale
    }
}
