import Foundation
import SwiftData

public struct LibraryChangeToken: Codable, Equatable, Sendable {
    public let profileID: UUID
    public let changeID: UUID
    public let deleted: Bool
}

// 不包含设备当前配置、连接、运行快照、节点选择、测速或缓存。
public struct LibrarySyncDocument: Codable, Equatable, Sendable {
    public let schemaVersion: Int
    public let profileID: UUID
    public let name: String
    public let source: ProfileSourceKind
    public let sourceRevisionID: UUID
    public let yaml: Data
    public let subscriptionURL: URL?
    public let order: Int
    public let collection: NodeCollectionSnapshot
}

extension LibrarySyncDocument {
    public func validate(expectedProfileID: UUID) throws {
        guard schemaVersion == 1, profileID == expectedProfileID, collection.profileID == profileID,
              !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, name.count <= 120,
              !yaml.isEmpty, yaml.count <= SnapshotReader.maximumSize, order >= 0, order <= 1_000_000 else { throw ProfileLibraryError.invalidContent }
        try collection.validate()
        guard try JSONEncoder().encode(collection).count <= 1024 * 1024 else { throw NodeCollectionError.invalidContent }
        if source == .subscription {
            guard let url = subscriptionURL, ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
                  url.host != nil, url.user == nil, url.password == nil, url.absoluteString.utf8.count <= 16384 else { throw ProfileLibraryError.invalidSource }
        } else if subscriptionURL != nil { throw ProfileLibraryError.invalidSource }
    }
    func sameUserContent(as other: Self) -> Bool {
        name == other.name && source == other.source && yaml == other.yaml && subscriptionURL == other.subscriptionURL && order == other.order &&
            collection.favorites == other.collection.favorites && collection.pins == other.collection.pins && collection.sortOrders == other.collection.sortOrders
    }
}

public struct LibrarySyncExport: Equatable, Sendable {
    public let token: LibraryChangeToken
    public let document: LibrarySyncDocument?
}

@Model final class StoredLibraryChange {
    @Attribute(.unique) var profileID: UUID
    var changeID: UUID
    @Attribute(originalName: "deleted") var isTombstone: Bool
    init(profileID: UUID, deleted: Bool) {
        self.profileID = profileID; changeID = UUID(); self.isTombstone = deleted
    }
    var token: LibraryChangeToken { LibraryChangeToken(profileID: profileID, changeID: changeID, deleted: isTombstone) }
}
