import Foundation

public struct LocalResourceRequirement: Codable, Equatable, Identifiable, Sendable {
    public let id: String
    public let kind: ResourceDescriptor.Kind
    public let name: String
    public let relativePath: String
    public let maximumSize: Int
    public init(id: String, kind: ResourceDescriptor.Kind, name: String, relativePath: String, maximumSize: Int) {
        self.id = id; self.kind = kind; self.name = name; self.relativePath = relativePath; self.maximumSize = maximumSize
    }
    public func validate() throws {
        let parts = relativePath.split(separator: "/", omittingEmptySubsequences: false)
        guard SnapshotResources.accepts(id), !name.isEmpty, name.utf8.count <= 512,
              !relativePath.isEmpty, relativePath.utf8.count <= 4096, !relativePath.contains("\\"),
              parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }),
              !relativePath.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) || $0.properties.generalCategory == .format }),
              maximumSize > 0, maximumSize <= (kind == .proxy ? SnapshotReader.maximumSize : SnapshotResources.maximumFileSize) else {
            throw LocalResourceAttachmentError.invalidContent
        }
    }
    public static func validate(_ requirements: [Self]) throws {
        guard requirements.count <= 64, Set(requirements.map(\.id)).count == requirements.count else { throw LocalResourceAttachmentError.invalidContent }
        for requirement in requirements { try requirement.validate() }
    }
    // 只按明确的资源标识匹配；同一规范路径的声明必须使用相同字节，不能静默改变 file 语义。
    public static func matching(_ resources: [SnapshotResource], requirements: [Self], requireComplete: Bool) throws -> [String: Data] {
        try validate(requirements)
        do { _ = try SnapshotResources.manifests(for: resources) } catch { throw LocalResourceAttachmentError.invalidContent }
        let declared = Dictionary(uniqueKeysWithValues: requirements.map { ($0.id, $0) })
        var result: [String: Data] = [:]
        for resource in resources {
            guard let requirement = declared[resource.filename], resource.content.count <= requirement.maximumSize else {
                throw LocalResourceAttachmentError.invalidContent
            }
            if let existing = result[requirement.relativePath], existing != resource.content { throw LocalResourceAttachmentError.invalidContent }
            result[requirement.relativePath] = resource.content
        }
        if requireComplete, requirements.contains(where: { result[$0.relativePath] == nil }) { throw ProfileResourceFailure.missingAttachment }
        return result
    }
}

public struct LocalResourceAttachmentFile: Equatable, Sendable {
    public let resourceID: String
    public let byteCount: Int
    public let digest: String
}
public struct LocalResourceAttachmentState: Equatable, Sendable {
    public let binding: LocalResourceAttachmentBinding
    public let storedRevisionID: UUID?
    public let matchingRevisionID: UUID?
    public let files: [LocalResourceAttachmentFile]
}
public struct LocalResourceInventory: Equatable, Sendable {
    public let state: LocalResourceAttachmentState
    public let requirements: [LocalResourceRequirement]
    public var missing: [LocalResourceRequirement] {
        let paths = Set(requirements.filter { item in state.files.contains(where: { $0.resourceID == item.id }) }.map(\.relativePath))
        return requirements.filter { !paths.contains($0.relativePath) }
    }
    public init(state: LocalResourceAttachmentState, requirements: [LocalResourceRequirement]) {
        self.state = state; self.requirements = requirements
    }
}
public protocol LocalResourceProviding: Sendable {
    func localResourceInventory(profileID: UUID, expectedSourceRevision: UUID) async throws -> LocalResourceInventory
    func saveLocalResources(_ resources: [SnapshotResource], binding: LocalResourceAttachmentBinding, replacing expectedRevisionID: UUID?) async throws -> LocalResourceInventory
    func removeLocalResources(binding: LocalResourceAttachmentBinding, expectedRevisionID: UUID) async throws -> LocalResourceInventory
}
