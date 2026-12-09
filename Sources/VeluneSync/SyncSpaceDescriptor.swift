import CryptoKit
import Foundation

public enum SyncBootstrapError: Error, Equatable {
    case invalidAccount, accountChanged, unsupportedSchema, invalidDescriptor, keyMismatch, superseded, spaceUnavailable
}

public struct SyncAccountIdentity: Equatable, Sendable {
    public let containerIdentifier: String
    public let accountRecordName: String
    public var accountDigest: String { Self.digest(Data(accountRecordName.utf8)) }
    public var storageID: String {
        Self.digest(Data("\(containerIdentifier.utf8.count):\(containerIdentifier)\(accountRecordName)".utf8))
    }
    public init(containerIdentifier: String, accountRecordName: String) throws {
        guard containerIdentifier.hasPrefix("iCloud."), containerIdentifier.utf8.count > 7, containerIdentifier.utf8.count <= 255,
              containerIdentifier.utf8.allSatisfy({ $0 == 45 || $0 == 46 || (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 95 }),
              !accountRecordName.isEmpty, accountRecordName.utf8.count <= 4096,
              !accountRecordName.utf8.contains(where: { $0 == 0 || $0 == 10 || $0 == 13 }) else { throw SyncBootstrapError.invalidAccount }
        self.containerIdentifier = containerIdentifier; self.accountRecordName = accountRecordName
    }
    static func digest(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
}

public struct SyncKeyReference: Equatable, Sendable {
    public let accountStorageID: String
    public let spaceID: UUID
    public let keyID: UUID
    public init(account: SyncAccountIdentity, spaceID: UUID, keyID: UUID) {
        accountStorageID = account.storageID; self.spaceID = spaceID; self.keyID = keyID
    }
    var accountName: String { accountStorageID + "." + spaceID.uuidString.lowercased() + "." + keyID.uuidString.lowercased() }
}

public struct SyncSpaceDescriptor: Codable, Equatable, Sendable {
    public let schemaVersion: Int
    public let containerIdentifier: String
    public let accountDigest: String
    public let spaceID: UUID
    public let keyID: UUID
    public let keyProof: Data

    public static func create(account: SyncAccountIdentity, key: SymmetricKey) throws -> Self {
        guard key.bitCount == 256 else { throw SyncBootstrapError.keyMismatch }
        let spaceID = UUID(), keyID = UUID()
        let proof = HMAC<SHA256>.authenticationCode(for: context(account, spaceID: spaceID, keyID: keyID), using: key)
        return Self(schemaVersion: 1, containerIdentifier: account.containerIdentifier, accountDigest: account.accountDigest,
                    spaceID: spaceID, keyID: keyID, keyProof: Data(proof))
    }
    public func validate(for account: SyncAccountIdentity) throws {
        guard schemaVersion == 1 else { throw SyncBootstrapError.unsupportedSchema }
        guard containerIdentifier == account.containerIdentifier, accountDigest == account.accountDigest else { throw SyncBootstrapError.accountChanged }
        guard keyProof.count == 32 else { throw SyncBootstrapError.invalidDescriptor }
    }
    public func verify(key: SymmetricKey, account: SyncAccountIdentity) throws {
        try validate(for: account)
        guard key.bitCount == 256,
              HMAC<SHA256>.isValidAuthenticationCode(keyProof, authenticating: Self.context(account, spaceID: spaceID, keyID: keyID), using: key) else { throw SyncBootstrapError.keyMismatch }
    }
    public func reference(account: SyncAccountIdentity) throws -> SyncKeyReference {
        try validate(for: account)
        return SyncKeyReference(account: account, spaceID: spaceID, keyID: keyID)
    }
    public var scope: SyncSpace {
        // accountDigest 来自已验证的 CloudKit 账号；不需要把原始账号名称写入描述记录。
        SyncSpace(accountDigest: accountDigest, spaceID: spaceID)
    }
    private static func context(_ account: SyncAccountIdentity, spaceID: UUID, keyID: UUID) -> Data {
        Data("velune.keycheck.v1|\(account.storageID)|\(spaceID)|\(keyID)".utf8)
    }
}

public protocol SyncKeyVault: Sendable {
    func key(for reference: SyncKeyReference) async throws -> SymmetricKey?
    func addKey(_ key: SymmetricKey, for reference: SyncKeyReference) async throws
}
public protocol SyncSpaceDirectory: Sendable {
    func currentAccount() async throws -> SyncAccountIdentity
    func descriptor(for account: SyncAccountIdentity) async throws -> SyncSpaceDescriptor?
    func createIfAbsent(_ candidate: SyncSpaceDescriptor, account: SyncAccountIdentity) async throws -> SyncSpaceDescriptor
}

public struct OpenedSyncSpace: Sendable {
    public let account: SyncAccountIdentity
    public let descriptor: SyncSpaceDescriptor
    public let key: SymmetricKey
}
public enum SyncBootstrapResult: Sendable {
    case unconfigured(SyncAccountIdentity)
    case waitingForKey(SyncAccountIdentity, SyncSpaceDescriptor)
    case ready(OpenedSyncSpace)
}
