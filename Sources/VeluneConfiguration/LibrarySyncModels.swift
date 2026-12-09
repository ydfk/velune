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
