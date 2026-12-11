import CryptoKit
import Foundation

public enum BackupError: Error, Equatable, Sendable {
    case invalidFile, unsupportedVersion, limitExceeded, invalidPassphrase, authenticationFailed
    case invalidArchive, invalidSelection, busy, stalePreview, scopeChanged, storage, offlineValidationUnavailable
}
public enum BackupLimits {
    public static let maximumPlaintextBytes = 64 * 1024 * 1024
    public static let maximumProfiles = 128
    public static let maximumPasswordBytes = 1024
    public static let minimumPasswordCharacters = 12
}

// 只保存便携资料，不携带同步身份、设备选择、运行快照或云端密钥。
public struct BackupArchive: Codable, Equatable, Sendable {
    public let schemaVersion: Int
    public let id: UUID
    public let createdAt: Date
    public let profiles: [LibrarySyncDocument]
    public init(profiles: [LibrarySyncDocument], createdAt: Date = Date()) {
        schemaVersion = 1; id = UUID(); self.createdAt = createdAt; self.profiles = profiles
    }
    public func validate() throws {
        guard schemaVersion == 1 else { throw BackupError.unsupportedVersion }
        guard profiles.count <= BackupLimits.maximumProfiles else { throw BackupError.limitExceeded }
        guard !profiles.isEmpty,
              Set(profiles.map(\.profileID)).count == profiles.count,
              createdAt.timeIntervalSince1970.isFinite else { throw BackupError.invalidArchive }
        var estimatedBytes = 0
        for profile in profiles {
            try profile.validate(expectedProfileID: profile.profileID)
            estimatedBytes += profile.yaml.count
            guard estimatedBytes <= BackupLimits.maximumPlaintextBytes else { throw BackupError.limitExceeded }
        }
    }
    public func encoded() throws -> Data {
        try validate()
        let encoder = JSONEncoder(); encoder.outputFormatting = .sortedKeys
        let envelope = BackupArchiveEnvelope(schemaVersion: schemaVersion, id: id, createdAt: createdAt)
        let template = try encoder.encode(envelope)
        guard let marker = template.range(of: Data("\"profiles\":[]".utf8)) else { throw BackupError.storage }
        // 空数组只出现在固定信封中；逐份追加，始终为右括号与后续字段预留容量。
        let closingBracket = marker.upperBound - 1
        let suffix = Data(template[closingBracket...])
        var result = Data(template[..<closingBracket])
        for (index, profile) in profiles.enumerated() {
            try Task.checkCancellation()
            let encoded = try encoder.encode(profile)
            let separator = index == 0 ? 0 : 1
            let remaining = BackupLimits.maximumPlaintextBytes - result.count - suffix.count - separator
            guard remaining >= 0, encoded.count <= remaining else { throw BackupError.limitExceeded }
            if separator != 0 { result.append(44) }
            result.append(encoded)
        }
        result.append(suffix)
        return result
    }
    public static func decode(_ data: Data) throws -> Self {
        guard !data.isEmpty, data.count <= BackupLimits.maximumPlaintextBytes else { throw BackupError.limitExceeded }
        do {
            let archive = try JSONDecoder().decode(Self.self, from: data)
            try archive.validate(); return archive
        } catch let error as BackupError { throw error }
        catch { throw BackupError.invalidArchive }
    }
    public func fingerprint() throws -> String {
        SHA256.hash(data: try encoded()).map { String(format: "%02x", $0) }.joined()
    }
}

public struct BackupRestoreRequest: Sendable {
    public let archive: BackupArchive
    public let fingerprint: String
    public let selectedIDs: Set<UUID>
    public let joinCurrentSync: Bool
    public let expectedBinding: LibrarySyncBinding?
    public init(archive: BackupArchive, selectedIDs: Set<UUID>, joinCurrentSync: Bool = false, expectedBinding: LibrarySyncBinding? = nil) throws {
        self.archive = archive; fingerprint = try archive.fingerprint(); self.selectedIDs = selectedIDs
        self.joinCurrentSync = joinCurrentSync; self.expectedBinding = expectedBinding
    }
}
public enum BackupValidationResult: Sendable { case ready, needsResources }
public protocol BackupProfileValidating: Sendable {
    func validateForBackupRestore(_ content: Data) async throws -> BackupValidationResult
}
public struct BackupRestoreResult: Sendable {
    public let profileIDs: [UUID]
    public let joinedSync: Bool
    public let needsPreparation: [UUID]
}

// 与 v1 的排序键 JSON 保持相同信封，不把完整资料再交给一次性编码器。
private struct BackupArchiveEnvelope: Encodable {
    let schemaVersion: Int
    let id: UUID
    let createdAt: Date
    let profiles: [LibrarySyncDocument] = []
}
