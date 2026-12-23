import Foundation

public struct CatalogMember: Codable, Equatable, Sendable {
    public let name: String
    public let type: String
    public let isGroup: Bool
    public let supportsUDP: Bool
    public init(name: String, type: String, isGroup: Bool = false, supportsUDP: Bool = true) {
        self.name = name; self.type = type; self.isGroup = isGroup; self.supportsUDP = supportsUDP
    }
}

public struct CatalogGroup: Codable, Equatable, Identifiable, Sendable {
    public let name: String
    public let type: String
    public let defaultSelection: String
    public let selectable: Bool
    public let hidden: Bool
    public let icon: String?
    public let members: [CatalogMember]
    public var id: String { name }

    public init(name: String, type: String, defaultSelection: String, selectable: Bool,
                hidden: Bool = false, icon: String? = nil, members: [CatalogMember]) {
        self.name = name; self.type = type; self.defaultSelection = defaultSelection
        self.selectable = selectable; self.hidden = hidden; self.icon = icon; self.members = members
    }
}

public struct OfflineNodeCatalog: Codable, Equatable, Sendable {
    public let schemaVersion: Int
    public let mode: String
    public let groups: [CatalogGroup]
    public static let maximumBytes = 2 * 1024 * 1024

    public init(mode: String, groups: [CatalogGroup]) { schemaVersion = 1; self.mode = mode; self.groups = groups }

    public func validate() throws {
        guard schemaVersion == 1, ["rule", "global", "direct"].contains(mode), groups.count <= 256,
              Set(groups.map(\.name)).count == groups.count else { throw PreparationCacheError.invalidEntry }
        var count = 0
        for group in groups {
            guard NodeFavorite.validName(group.name), NodeFavorite.validName(group.type), group.type.utf8.count <= 128,
                  group.defaultSelection.isEmpty || NodeFavorite.validName(group.defaultSelection),
                  group.members.count <= 4096, group.members.count <= 16384 - count else {
                throw PreparationCacheError.invalidEntry
            }
            count += group.members.count
            for member in group.members {
                guard NodeFavorite.validName(member.name), NodeFavorite.validName(member.type), member.type.utf8.count <= 128 else {
                    throw PreparationCacheError.invalidEntry
                }
            }
        }
    }
}

public enum CatalogAvailability: String, Codable, Sendable { case available, exceedsLimit, unavailable }

public struct PreparedProfile: Sendable {
    public let snapshot: RuntimeSnapshot
    public let sourceRevisionID: UUID
    public let preparedAt: Date
    public let catalog: OfflineNodeCatalog?
    public let catalogAvailability: CatalogAvailability
    public let localAttachmentRevisionID: UUID?
    public let target: RuntimeTarget
    public let adaptationReport: AdaptationReport?
    public init(snapshot: RuntimeSnapshot, sourceRevisionID: UUID, preparedAt: Date, catalog: OfflineNodeCatalog?,
                catalogAvailability: CatalogAvailability, localAttachmentRevisionID: UUID? = nil,
                target: RuntimeTarget = .appleTunnel, adaptationReport: AdaptationReport? = nil) {
        self.snapshot = snapshot; self.sourceRevisionID = sourceRevisionID; self.preparedAt = preparedAt
        self.catalog = catalog; self.catalogAvailability = catalogAvailability; self.localAttachmentRevisionID = localAttachmentRevisionID
        self.target = target; self.adaptationReport = adaptationReport
    }
}

public enum PreparationCacheError: Error, Equatable { case invalidEntry, exceedsLimit, busy, missing, versionMismatch, corrupted }
