import CryptoKit
import Foundation

public struct NodeFavorite: Codable, Equatable, Identifiable, Sendable {
    public let group: String
    public let node: String
    public let kind: String
    public var id: String { Self.key([group, node, kind]) }

    public init(group: String, node: String, kind: String) { self.group = group; self.node = node; self.kind = kind }

    static func key(_ parts: [String]) -> String {
        var content = Data()
        for part in parts {
            content.append(contentsOf: String(part.utf8.count).utf8)
            content.append(58)
            content.append(contentsOf: part.utf8)
        }
        return SHA256.hash(data: content).map { String(format: "%02x", $0) }.joined()
    }

    var isValid: Bool { Self.validName(group) && Self.validName(node) && Self.validName(kind) && kind.utf8.count <= 128 }
    static func validName(_ name: String) -> Bool {
        !name.isEmpty && name.utf8.count <= 512 && !name.utf8.contains(where: { $0 == 0 || $0 == 10 || $0 == 13 })
    }
}

public struct PinnedNodeGroup: Codable, Equatable, Identifiable, Sendable {
    public let name: String
    public let kind: String
    public var id: String { NodeFavorite.key([name]) }
    public init(name: String, kind: String) { self.name = name; self.kind = kind }
    var isValid: Bool { NodeFavorite.validName(name) && NodeFavorite.validName(kind) && kind.utf8.count <= 128 }
}

public enum NodeSortOrder: String, Codable, CaseIterable, Sendable { case configuration, name, latency }

public enum NodeCollectionEdit: Sendable {
    case favorite(NodeFavorite, enabled: Bool)
    case pin(PinnedNodeGroup, enabled: Bool)
    case reorderFavorites([String])
    case reorderPins([String])
    case sort(group: String, order: NodeSortOrder)
}

public struct NodeCollectionSnapshot: Codable, Equatable, Sendable {
    public let schemaVersion: Int
    public let profileID: UUID
    public private(set) var revisionID: UUID?
    public private(set) var parentRevisionID: UUID?
    public private(set) var favorites: [NodeFavorite]
    public private(set) var pins: [PinnedNodeGroup]
    public private(set) var sortOrders: [String: NodeSortOrder]

    public init(profileID: UUID) {
        schemaVersion = 1; self.profileID = profileID; revisionID = nil; parentRevisionID = nil
        favorites = []; pins = []; sortOrders = [:]
    }

    func copied(to profileID: UUID, revisionID: UUID) -> Self {
        var copy = Self(profileID: profileID)
        copy.revisionID = revisionID; copy.favorites = favorites; copy.pins = pins; copy.sortOrders = sortOrders
        return copy
    }

    public func contains(_ favorite: NodeFavorite) -> Bool { favorites.contains { $0.id == favorite.id } }

    func applying(_ edit: NodeCollectionEdit) throws -> Self {
        var next = self
        switch edit {
        case .favorite(let item, let enabled):
            guard item.isValid else { throw NodeCollectionError.invalidContent }
            next.favorites.removeAll { $0.id == item.id }
            if enabled {
                // 已有项目再次收藏不改变其排序。
                if let index = favorites.firstIndex(where: { $0.id == item.id }) { next.favorites.insert(item, at: index) }
                else { next.favorites.append(item) }
            }
        case .pin(let item, let enabled):
            guard item.isValid else { throw NodeCollectionError.invalidContent }
            next.pins.removeAll { $0.id == item.id }
            if enabled {
                if let index = pins.firstIndex(where: { $0.id == item.id }) { next.pins.insert(item, at: index) }
                else { next.pins.append(item) }
            }
        case .reorderFavorites(let ids): next.favorites = try reordered(favorites, ids: ids)
        case .reorderPins(let ids): next.pins = try reordered(pins, ids: ids)
        case .sort(let group, let order):
            guard NodeFavorite.validName(group) else { throw NodeCollectionError.invalidContent }
            if order == .configuration { next.sortOrders.removeValue(forKey: group) }
            else { next.sortOrders[group] = order }
        }
        if next == self { return self }
        next.parentRevisionID = revisionID; next.revisionID = UUID()
        try next.validate()
        return next
    }

    func validate() throws {
        guard schemaVersion == 1, favorites.count <= 1024, pins.count <= 128, sortOrders.count <= 256,
              favorites.allSatisfy(\.isValid), pins.allSatisfy(\.isValid),
              sortOrders.keys.allSatisfy(NodeFavorite.validName),
              Set(favorites.map(\.id)).count == favorites.count, Set(pins.map(\.id)).count == pins.count,
              revisionID == nil ? (parentRevisionID == nil && favorites.isEmpty && pins.isEmpty && sortOrders.isEmpty)
                  : revisionID != parentRevisionID else { throw NodeCollectionError.invalidContent }
    }

    private func reordered<T: Identifiable>(_ items: [T], ids: [String]) throws -> [T] where T.ID == String {
        guard ids.count == items.count, Set(ids).count == ids.count, Set(ids) == Set(items.map(\.id)) else {
            throw NodeCollectionError.staleOrder
        }
        let values = Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0) })
        return ids.map { values[$0]! }
    }
}

public enum NodeCollectionError: Error { case invalidContent, staleOrder, unavailable }

public protocol NodeCollectionStoring: Sendable {
    func nodeCollection(for profileID: UUID) async throws -> NodeCollectionSnapshot
    func updateNodeCollection(for profileID: UUID, edit: NodeCollectionEdit) async throws -> NodeCollectionSnapshot
}

// 返回原始下标，延迟相同或未知时保留配置顺序，不把失败显示成零延迟。
public enum NodeDisplayOrder {
    public static func indices(names: [String], delays: [String: UInt16], order: NodeSortOrder) -> [Int] {
        names.indices.sorted { lhs, rhs in
            switch order {
            case .configuration: return lhs < rhs
            case .name:
                let comparison = names[lhs].localizedStandardCompare(names[rhs])
                return comparison == .orderedSame ? lhs < rhs : comparison == .orderedAscending
            case .latency:
                let left = delays[names[lhs]], right = delays[names[rhs]]
                if let left, let right { return left == right ? lhs < rhs : left < right }
                if left != nil { return true }
                if right != nil { return false }
                return lhs < rhs
            }
        }
    }
}
