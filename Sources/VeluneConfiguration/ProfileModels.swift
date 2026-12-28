import Foundation

public enum ProfileSourceKind: String, Codable, Sendable { case local, subscription }

public struct SubscriptionUsage: Codable, Equatable, Sendable {
    public let uploaded: UInt64?
    public let downloaded: UInt64?
    public let total: UInt64?
    public let expiresAt: Date?

    public var used: UInt64? {
        guard let uploaded, let downloaded else { return nil }
        let result = uploaded.addingReportingOverflow(downloaded)
        return result.overflow ? nil : result.partialValue
    }

    public static func parse(_ header: String?) -> Self? {
        guard let header else { return nil }
        var values: [String: UInt64] = [:]
        for field in header.split(separator: ";") {
            let pair = field.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            guard pair.count == 2, ["upload", "download", "total", "expire"].contains(pair[0].lowercased()), let number = UInt64(pair[1]) else { continue }
            values[pair[0].lowercased()] = number
        }
        guard !values.isEmpty else { return nil }
        let expiry = values["expire"].flatMap { $0 > 0 && $0 <= 253402300799 ? Date(timeIntervalSince1970: Double($0)) : nil }
        return Self(uploaded: values["upload"], downloaded: values["download"], total: values["total"], expiresAt: expiry)
    }
}

public struct ProfileRecord: Identifiable, Codable, Equatable, Sendable {
    public let id: UUID
    public let name: String
    public let source: ProfileSourceKind
    public let revisionID: UUID
    public let updatedAt: Date
    public let order: Int
    public let usage: SubscriptionUsage?
}

public struct DownloadedSubscription: Sendable {
    public let content: Data?
    public let etag: String?
    public let usage: SubscriptionUsage?
    public let profileUpdateIntervalHours: Int?

    public init(content: Data?, etag: String? = nil, usage: SubscriptionUsage? = nil, profileUpdateIntervalHours: Int? = nil) {
        self.content = content
        self.etag = etag
        self.usage = usage
        self.profileUpdateIntervalHours = profileUpdateIntervalHours
    }
}

public protocol SubscriptionFetching: Sendable {
    func fetch(_ url: URL, etag: String?) async throws -> DownloadedSubscription
}

public protocol ProfileValidating: Sendable {
    func validate(_ content: Data) async throws
}

public protocol ProfileSecretStoring: Sendable {
    func saveSource(_ url: URL, for id: UUID) throws
    func source(for id: UUID) throws -> URL
    func removeSource(for id: UUID) throws
}

public enum ProfileLibraryError: Error, Equatable {
    case invalidName
    case invalidSource
    case invalidContent
    case fileUnavailable
    case deferredValidationUnavailable
    case notFound
    case notSubscription
    case remoteReadOnly
    case revisionConflict
    case corruptStore
    case credentialsUnavailable
    case sourceCredentialsMissing
}
