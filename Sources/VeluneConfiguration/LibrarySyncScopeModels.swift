import Foundation
import SwiftData
#if SWIFT_PACKAGE
import VeluneSync
#endif

public enum LibrarySyncError: Error, Equatable {
    case scopeDisabled, belongsToAnotherScope, invalidMembership, invalidExport, conflictingReceipt, queueFull, scopedAcknowledgementRequired, busy
}
public struct LibrarySyncBinding: Equatable, Sendable {
    public let accountStorageID: String
    public let accountDigest: String
    public let spaceID: UUID
    init(_ opened: OpenedSyncSpace) {
        accountStorageID = opened.account.storageID; accountDigest = opened.account.accountDigest; spaceID = opened.descriptor.spaceID
    }
    init(accountStorageID: String, accountDigest: String, spaceID: UUID) {
        self.accountStorageID = accountStorageID; self.accountDigest = accountDigest; self.spaceID = spaceID
    }
    var isValid: Bool { [accountStorageID, accountDigest].allSatisfy { $0.utf8.count == 64 && $0.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) } } }
}
public struct LibrarySyncMembershipStatus: Sendable {
    public let profileID: UUID
    public let binding: LibrarySyncBinding
    public let acknowledgedRevisionID: UUID?
    public let acknowledgedTombstone: Bool
}
public struct PreparedLibrarySyncExport: Sendable {
    public let encrypted: EncryptedSyncRecord
    public let confirmed: Bool
    public var fingerprint: String { SyncRecordCipher.fingerprint(of: encrypted) }
}

@Model final class StoredLibrarySyncMembership {
    @Attribute(.unique) var profileID: UUID
    var accountStorageID: String
    var accountDigest: String
    var spaceID: UUID
    var acknowledgedRevisionID: UUID?
    var acknowledgedFingerprint: String?
    var acknowledgedTombstone: Bool
    init(profileID: UUID, binding: LibrarySyncBinding) {
        self.profileID = profileID; accountStorageID = binding.accountStorageID; accountDigest = binding.accountDigest
        spaceID = binding.spaceID; acknowledgedRevisionID = nil; acknowledgedFingerprint = nil; acknowledgedTombstone = false
    }
    var binding: LibrarySyncBinding { LibrarySyncBinding(accountStorageID: accountStorageID, accountDigest: accountDigest, spaceID: spaceID) }
}
@Model final class StoredLibrarySyncExport {
    @Attribute(.unique) var profileID: UUID
    var accountStorageID: String
    var spaceID: UUID
    var revisionID: UUID
    var payload: Data
    var uploadState: String
    init(record: EncryptedSyncRecord, binding: LibrarySyncBinding, payload: Data) {
        profileID = record.version.profileID; revisionID = record.version.revisionID
        accountStorageID = binding.accountStorageID; spaceID = binding.spaceID; self.payload = payload; uploadState = "queued"
    }
}
