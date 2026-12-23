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
    public var displayName: String {
        name.unicodeScalars.map { value in
            CharacterSet.controlCharacters.contains(value) || value.properties.generalCategory == .format ? "\\u{\(String(value.value, radix: 16))}" : String(value)
        }.joined()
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
        guard requirements.count <= SnapshotResources.maximumCount, Set(requirements.map(\.id)).count == requirements.count else { throw LocalResourceAttachmentError.invalidContent }
        for requirement in requirements { try requirement.validate() }
    }
    // 只按明确的资源标识匹配；同一规范路径的声明必须使用相同字节，不能静默改变 file 语义。
    public static func matching(_ resources: [SnapshotResource], requirements: [Self], requireComplete: Bool) throws -> [String: Data] {
        try validate(requirements)
        do { _ = try SnapshotResources.manifests(for: resources) } catch { throw LocalResourceAttachmentError.invalidContent }
        let declared = Dictionary(uniqueKeysWithValues: requirements.map { ($0.id, $0) })
        var result: [String: Data] = [:]
        for resource in resources {
            guard let requirement = declared[resource.filename],
                  resource.content.count <= requirements.reduce(requirement.maximumSize, { $1.relativePath == requirement.relativePath ? min($0, $1.maximumSize) : $0 }) else {
                throw LocalResourceAttachmentError.invalidContent
            }
            if let existing = result[requirement.relativePath], existing != resource.content { throw LocalResourceAttachmentError.invalidContent }
            result[requirement.relativePath] = resource.content
        }
        if requireComplete, requirements.contains(where: { result[$0.relativePath] == nil }) { throw ProfileResourceFailure.missingAttachment }
        return result
    }
    public static func replacing(_ resource: SnapshotResource, in previous: [SnapshotResource], requirements: [Self]) throws -> [SnapshotResource] {
        try validate(requirements)
        guard let selected = requirements.first(where: { $0.id == resource.filename }) else { throw LocalResourceAttachmentError.invalidContent }
        let samePath = Set(requirements.filter { $0.relativePath == selected.relativePath }.map(\.id))
        let updated = previous.filter { !samePath.contains($0.filename) } + [resource]
        _ = try matching(updated, requirements: requirements, requireComplete: false)
        return updated
    }
}

public struct LocalResourceAttachmentFile: Equatable, Sendable {
    public let resourceID: String
    public let byteCount: Int
    public let digest: String
    public init(resourceID: String, byteCount: Int, digest: String) { self.resourceID = resourceID; self.byteCount = byteCount; self.digest = digest }
}
public struct LocalResourceAttachmentState: Equatable, Sendable {
    public let binding: LocalResourceAttachmentBinding
    public let storedRevisionID: UUID?
    public let matchingRevisionID: UUID?
    public let files: [LocalResourceAttachmentFile]
    public init(binding: LocalResourceAttachmentBinding, storedRevisionID: UUID?, matchingRevisionID: UUID?, files: [LocalResourceAttachmentFile]) {
        self.binding = binding; self.storedRevisionID = storedRevisionID; self.matchingRevisionID = matchingRevisionID; self.files = files
    }
}
public struct LocalResourceInventory: Equatable, Sendable {
    public let state: LocalResourceAttachmentState
    public let requirements: [LocalResourceRequirement]
    public let preparedRevisionID: UUID?
    public let preparedAt: Date?
    public var missing: [LocalResourceRequirement] {
        let paths = Set(requirements.filter { item in state.files.contains(where: { $0.resourceID == item.id }) }.map(\.relativePath))
        return requirements.filter { !paths.contains($0.relativePath) }
    }
    public init(state: LocalResourceAttachmentState, requirements: [LocalResourceRequirement], preparedRevisionID: UUID? = nil, preparedAt: Date? = nil) {
        self.state = state; self.requirements = requirements; self.preparedRevisionID = preparedRevisionID; self.preparedAt = preparedAt
    }
    public func validate() throws {
        try state.binding.validate(); try LocalResourceRequirement.validate(requirements)
        guard (state.matchingRevisionID == nil ? state.files.isEmpty : state.matchingRevisionID == state.storedRevisionID),
              state.files.count <= SnapshotResources.maximumCount, Set(state.files.map(\.resourceID)).count == state.files.count,
              (preparedRevisionID == nil) == (preparedAt == nil), preparedAt.map({ $0.timeIntervalSince1970.isFinite }) != false,
              preparedAt == nil || requirements.isEmpty || (state.matchingRevisionID != nil && missing.isEmpty) else { throw LocalResourceAttachmentError.invalidContent }
        var total = 0
        var paths: [String: LocalResourceAttachmentFile] = [:]
        for file in state.files {
            guard let requirement = requirements.first(where: { $0.id == file.resourceID }),
                  file.byteCount > 0, file.byteCount <= requirements.reduce(requirement.maximumSize, { $1.relativePath == requirement.relativePath ? min($0, $1.maximumSize) : $0 }),
                  file.byteCount <= SnapshotResources.maximumTotalSize - total, file.digest.utf8.count == 64,
                  file.digest.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { throw LocalResourceAttachmentError.invalidContent }
            if let other = paths[requirement.relativePath], other.digest != file.digest || other.byteCount != file.byteCount { throw LocalResourceAttachmentError.invalidContent }
            paths[requirement.relativePath] = file; total += file.byteCount
        }
    }
}
public protocol LocalResourceProviding: Sendable {
    func localResourceInventory(profileID: UUID, expectedSourceRevision: UUID) async throws -> LocalResourceInventory
    func saveLocalResource(_ resource: SnapshotResource, binding: LocalResourceAttachmentBinding, replacing expectedRevisionID: UUID?) async throws -> LocalResourceInventory
    func saveLocalResources(_ resources: [SnapshotResource], binding: LocalResourceAttachmentBinding, replacing expectedRevisionID: UUID?) async throws -> LocalResourceInventory
    func removeLocalResources(binding: LocalResourceAttachmentBinding, expectedRevisionID: UUID) async throws -> LocalResourceInventory
}
