import Foundation

public struct ProfileRevisionDocument: Sendable {
    public let record: ProfileRecord
    public let content: Data
    public init(record: ProfileRecord, content: Data) { self.record = record; self.content = content }
}
extension ProfileLibrary {
    // 同一个 actor 临界段内取得记录与经摘要验证的原文，避免跨次读取混合版本。
    public func revisionDocument(for id: UUID) throws -> ProfileRevisionDocument {
        let profile = try entity(id)
        return ProfileRevisionDocument(record: try profile.record(),
            content: try files.read(profile: id, revision: profile.revisionID, expectedDigest: profile.digest))
    }
}
