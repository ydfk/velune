import Foundation

// 只包含读取时的 YAML 原文字节；不带来源凭据、运行快照或本地附件。
public struct ProfileYAMLExport: Sendable, Equatable {
    public let profileID: UUID
    public let revisionID: UUID
    public let source: ProfileSourceKind
    public let content: Data
    public let filename: String
    public let digest: String

    public init(document: ProfileRevisionDocument) throws {
        guard !document.content.isEmpty, document.content.count <= SnapshotReader.maximumSize else { throw ProfileLibraryError.invalidContent }
        profileID = document.record.id; revisionID = document.record.revisionID; source = document.record.source
        content = document.content; digest = SnapshotReader.digest(content)
        filename = Self.filename(for: document.record.name)
    }

    private static func filename(for name: String) -> String {
        let forbidden = CharacterSet.controlCharacters.union(CharacterSet(charactersIn: "/\\:*?\"<>|"))
        let bounded = name.unicodeScalars.prefix(512).map { String($0) }.joined()
        let cleaned = bounded.precomposedStringWithCanonicalMapping.unicodeScalars.map { scalar in
            forbidden.contains(scalar) || scalar.properties.generalCategory == .format ? "_" : String(scalar)
        }.joined().trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ".")))
        var stem = ""
        for character in cleaned {
            guard stem.utf8.count + String(character).utf8.count <= 120 else { break }
            stem.append(character)
        }
        if stem.lowercased().hasSuffix(".yaml") { stem.removeLast(5) }
        else if stem.lowercased().hasSuffix(".yml") { stem.removeLast(4) }
        if stem.isEmpty { stem = "配置" }
        return "Velune-" + stem + ".yaml"
    }
}

public protocol ProfileYAMLExportProviding: Sendable {
    func yamlExport(profileID: UUID, expectedRevisionID: UUID, expectedSource: ProfileSourceKind) async throws -> ProfileYAMLExport
}
extension ProfileLibrary: ProfileYAMLExportProviding {
    // 同一 actor 临界段内核对身份并取得经摘要验证的原文；导出不触发下载或准备。
    public func yamlExport(profileID: UUID, expectedRevisionID: UUID, expectedSource: ProfileSourceKind) throws -> ProfileYAMLExport {
        try Task.checkCancellation()
        let document = try revisionDocument(for: profileID)
        guard document.record.revisionID == expectedRevisionID, document.record.source == expectedSource else {
            throw ProfileLibraryError.revisionConflict
        }
        let result = try ProfileYAMLExport(document: document)
        try Task.checkCancellation()
        return result
    }
}
