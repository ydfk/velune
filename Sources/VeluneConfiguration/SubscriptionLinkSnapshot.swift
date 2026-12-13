import Foundation

// 仅在用户打开订阅链接页面后读取；地址与资料身份在同一 actor 临界段内取得。
public struct SubscriptionLinkSnapshot: Sendable, Equatable {
    public let profileID: UUID
    public let revisionID: UUID
    public let text: String
    public var content: Data { Data(text.utf8) }

    public init(record: ProfileRecord, source: URL) throws {
        guard record.source == .subscription else { throw ProfileLibraryError.notSubscription }
        guard ["http", "https"].contains(source.scheme?.lowercased() ?? ""), source.host != nil,
              source.user == nil, source.password == nil, source.absoluteString.utf8.count <= 16384 else {
            throw ProfileLibraryError.invalidSource
        }
        profileID = record.id; revisionID = record.revisionID; text = source.absoluteString
    }
}
public protocol SubscriptionLinkProviding: Sendable {
    func subscriptionLink(profileID: UUID, expectedRevisionID: UUID) async throws -> SubscriptionLinkSnapshot
}
extension ProfileLibrary: SubscriptionLinkProviding {
    public func subscriptionLink(profileID: UUID, expectedRevisionID: UUID) throws -> SubscriptionLinkSnapshot {
        try Task.checkCancellation()
        let stored = try entity(profileID), record = try stored.record()
        guard record.source == .subscription else { throw ProfileLibraryError.notSubscription }
        guard record.revisionID == expectedRevisionID else { throw ProfileLibraryError.revisionConflict }
        let source = try secrets.source(for: stored.sourceCredentialID ?? profileID)
        let result = try SubscriptionLinkSnapshot(record: record, source: source)
        try Task.checkCancellation()
        return result
    }
}
