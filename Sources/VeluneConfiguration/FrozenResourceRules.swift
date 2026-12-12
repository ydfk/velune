import Foundation

public struct PreparedRuleBinding: Equatable, Sendable {
    public let profileID: UUID
    public let sourceRevisionID: UUID
    public let preparedRevisionID: UUID
    public init(profileID: UUID, sourceRevisionID: UUID, preparedRevisionID: UUID) {
        self.profileID = profileID; self.sourceRevisionID = sourceRevisionID; self.preparedRevisionID = preparedRevisionID
    }
}
public struct ResourceRuleQuery: Codable, Equatable, Sendable {
    public enum Action: String, Codable, Sendable { case list, text }
    public let action: Action
    public let providerID: String
    public let query: String
    public let offset: Int
    public let limit: Int
    public let memberIndex: Int?
    public init(action: Action = .list, providerID: String, query: String = "", offset: Int = 0, limit: Int = 16, memberIndex: Int? = nil) {
        self.action = action; self.providerID = providerID; self.query = query; self.offset = offset; self.limit = limit; self.memberIndex = memberIndex
    }
    public func validate() throws {
        guard SnapshotResources.accepts(providerID), offset >= 0, query.utf8.count <= 256,
              !query.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) || $0.properties.generalCategory == .format }) else { throw PreparationCacheError.invalidEntry }
        switch action {
        case .list: guard memberIndex == nil, (1...32).contains(limit), offset <= 100000 else { throw PreparationCacheError.invalidEntry }
        case .text: guard query.isEmpty, limit == 0, memberIndex.map({ $0 >= 0 && $0 < 100000 }) == true, offset <= SnapshotReader.maximumSize else { throw PreparationCacheError.invalidEntry }
        }
    }
}
public struct FrozenRuleMember: Codable, Equatable, Identifiable, Sendable {
    public let index: Int
    public let preview: String
    public let truncated: Bool
    public let totalBytes: Int
    public var id: Int { index }
}
public struct FrozenRulePage: Codable, Equatable, Sendable {
    public let items: [FrozenRuleMember]
    public let total: Int
    public let memberTotal: Int
    public let nextOffset: Int?
}
public struct FrozenRuleText: Codable, Equatable, Sendable {
    public let memberIndex: Int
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
}
public struct FrozenRuleReply: Codable, Equatable, Sendable {
    public static let maximumBytes = 16 * 1024
    public let schemaVersion: Int
    public let providerID: String
    public let page: FrozenRulePage?
    public let text: FrozenRuleText?
    public func validate(for request: ResourceRuleQuery) throws {
        try request.validate()
        guard schemaVersion == 1, providerID == request.providerID else { throw PreparationCacheError.invalidEntry }
        switch request.action {
        case .list:
            guard text == nil, let page, page.memberTotal >= 0, page.memberTotal <= 100000,
                  page.total >= request.offset, page.total <= page.memberTotal,
                  page.items.count <= request.limit, page.items.count <= page.total - request.offset else { throw PreparationCacheError.invalidEntry }
            let indices = page.items.map(\.index)
            guard indices == indices.sorted(), Set(indices).count == indices.count,
                  page.nextOffset == nil ? page.items.count == page.total - request.offset : !page.items.isEmpty && page.nextOffset == request.offset + page.items.count && page.items.count < page.total - request.offset else { throw PreparationCacheError.invalidEntry }
            for item in page.items {
                guard item.index >= 0, item.index < page.memberTotal, item.totalBytes >= 0, item.totalBytes <= SnapshotReader.maximumSize,
                      item.preview.utf8.count <= 256,
                      !item.preview.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) || $0.properties.generalCategory == .format }),
                      item.truncated || item.totalBytes == item.preview.utf8.count else { throw PreparationCacheError.invalidEntry }
            }
        case .text:
            guard page == nil, let text, text.memberIndex == request.memberIndex, text.offset == request.offset,
                  text.totalBytes >= text.offset, text.totalBytes <= SnapshotReader.maximumSize,
                  text.text.utf8.count <= 1024, text.text.utf8.count <= text.totalBytes - text.offset,
                  text.nextOffset == nil ? text.text.utf8.count == text.totalBytes - text.offset : !text.text.isEmpty && text.nextOffset == text.offset + text.text.utf8.count && text.text.utf8.count < text.totalBytes - text.offset else { throw PreparationCacheError.invalidEntry }
        }
    }
}
public protocol PreparedRuleProviding: Sendable {
    func readPreparedRules(_ binding: PreparedRuleBinding, query: ResourceRuleQuery) async throws -> FrozenRuleReply
}
