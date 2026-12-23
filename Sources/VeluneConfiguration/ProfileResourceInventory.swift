import Foundation

public struct ResourceDescriptor: Codable, Equatable, Identifiable, Sendable {
    public enum Kind: String, Codable, Sendable { case proxy, rule, geodata }
    public enum Source: String, Codable, Sendable { case http, file, inline }
    public let id: String
    public let kind: Kind
    public let name: String
    public let sourceType: Source
    public let format: String
    public let behavior: String
    public let declaredInlineCount: Int?
    public let preparedPayloadCount: Int?
    public var displayName: String {
        name.unicodeScalars.map { scalar in
            if CharacterSet.controlCharacters.contains(scalar) || scalar.properties.generalCategory == .format { return "\\u{\(String(scalar.value, radix: 16))}" }
            return String(scalar)
        }.joined()
    }
    var isValid: Bool {
        guard SnapshotResources.accepts(id), !name.isEmpty, name.utf8.count <= 512,
              !name.contains(where: { $0 == "\n" || $0 == "\r" || $0 == "\0" }) else { return false }
        if kind == .geodata {
            let formats = ["GeoSite.dat": "dat", "GeoIP.dat": "dat", "Country.mmdb": "mmdb", "ASN.mmdb": "mmdb"]
            let names = ["GeoSite.dat": "geosite", "GeoIP.dat": "geoip", "Country.mmdb": "mmdb", "ASN.mmdb": "asn"]
            guard let key = names[name], id == SnapshotReader.digest(Data(("geodata\0" + key).utf8)) + ".dat" else { return false }
            return RuntimeResourceStager.geodataFilenames.contains(id) && formats[name] == format && behavior.isEmpty &&
                sourceType != .inline && declaredInlineCount == nil && preparedPayloadCount == nil
        }
        let ruleFormat = ["yaml", "text"].contains(format) ||
            (format == "mrs" && sourceType != .inline && ["domain", "ipcidr"].contains(behavior))
        return (kind == .proxy ? format == "yaml" && behavior.isEmpty : ruleFormat && ["domain", "ipcidr", "classical"].contains(behavior)) &&
            (sourceType == .inline ? declaredInlineCount.map { $0 >= 0 } == true : declaredInlineCount == nil) &&
            preparedPayloadCount.map { $0 >= 0 } != false
    }
    func matchesPreparation(_ prepared: Bool) -> Bool {
        kind == .geodata ? preparedPayloadCount == nil : (preparedPayloadCount != nil) == prepared
    }

}
public struct ResourceMetadataCatalog: Codable, Equatable, Sendable {
    public static let maximumBytes = 2 * 1024 * 1024
    public let schemaVersion: Int
    public let providers: [ResourceDescriptor]
    public func validate(prepared: Bool) throws {
        guard schemaVersion == 1, providers.count <= SnapshotResources.maximumCount, Set(providers.map(\.id)).count == providers.count,
              providers.allSatisfy({ $0.isValid && $0.matchesPreparation(prepared) }) else { throw PreparationCacheError.invalidEntry }
    }
}
public struct ResourceFileSummary: Equatable, Sendable {
    public let byteCount: Int
    public let digest: String
    public init(byteCount: Int, digest: String) { self.byteCount = byteCount; self.digest = digest }
}
public struct PreparedResourceEntry: Equatable, Identifiable, Sendable {
    public let descriptor: ResourceDescriptor
    public let file: ResourceFileSummary?
    public var id: String { descriptor.id }
    public init(descriptor: ResourceDescriptor, file: ResourceFileSummary?) { self.descriptor = descriptor; self.file = file }
}
public struct ProfileResourceInventory: Equatable, Sendable {
    public let profileID: UUID
    public let sourceRevisionID: UUID
    public let preparedRevisionID: UUID?
    public let preparedAt: Date?
    public let preparedYAMLDigest: String?
    public let entries: [PreparedResourceEntry]
    public init(profileID: UUID, sourceRevisionID: UUID, preparedRevisionID: UUID?, preparedAt: Date?, preparedYAMLDigest: String?, entries: [PreparedResourceEntry]) {
        self.profileID = profileID; self.sourceRevisionID = sourceRevisionID; self.preparedRevisionID = preparedRevisionID
        self.preparedAt = preparedAt; self.preparedYAMLDigest = preparedYAMLDigest; self.entries = entries
    }
    public func validate() throws {
        guard entries.count <= SnapshotResources.maximumCount, Set(entries.map(\.id)).count == entries.count,
              (preparedRevisionID == nil) == (preparedAt == nil), (preparedAt == nil) == (preparedYAMLDigest == nil),
              preparedYAMLDigest.map(Self.validDigest) != false,
              preparedAt.map({ $0 >= Date(timeIntervalSince1970: 0) && $0 <= Date.distantFuture }) != false else { throw PreparationCacheError.invalidEntry }
        var bytes = 0
        for entry in entries {
            guard entry.descriptor.isValid, entry.descriptor.matchesPreparation(preparedAt != nil) else { throw PreparationCacheError.invalidEntry }
            if let file = entry.file {
                guard preparedAt != nil, entry.descriptor.sourceType != .inline, file.byteCount > 0,
                      file.byteCount <= SnapshotResources.maximumFileSize, file.byteCount <= SnapshotResources.maximumTotalSize - bytes,
                      Self.validDigest(file.digest) else { throw PreparationCacheError.invalidEntry }
                bytes += file.byteCount
            } else if preparedAt != nil && entry.descriptor.sourceType != .inline { throw PreparationCacheError.invalidEntry }
        }
    }
    private static func validDigest(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
}
public protocol ProfileResourceProviding: Sendable {
    func resourceInventory(profileID: UUID, expectedSourceRevision: UUID) async throws -> ProfileResourceInventory
    func refreshResources(profileID: UUID, expectedSourceRevision: UUID) async throws -> ProfileResourceInventory
}
