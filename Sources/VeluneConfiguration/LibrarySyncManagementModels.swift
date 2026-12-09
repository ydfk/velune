import Foundation
#if SWIFT_PACKAGE
import VeluneSync
#endif

public enum SyncManagementPhase: Sendable { case disabled, unavailable, needsCreation, waitingForKey, readyToJoin, enabled }
public enum SyncManagementIssue: Error, Sendable {
    case unavailable, busy, accountUnavailable, accountChanged, spaceMissing, keyUnavailable, invalidData, legacyData, storage, network, quota, conflict, queueFull, keyMismatch, stalePreview
}
public enum SyncEnrollmentKind: Sendable { case available, joined, otherSpace }
public struct SyncEnrollmentOption: Identifiable, Sendable {
    public let id: UUID
    public let name: String
    public let kind: SyncEnrollmentKind
}
public struct SyncManagementState: Sendable {
    public var phase: SyncManagementPhase = .disabled
    public var issue: SyncManagementIssue?
    public var profiles: [SyncEnrollmentOption] = []
    public var queued = 0
    public var localPending = 0
    public var remotePending = 0
    public var unmatchedReceipts = 0
    public var collisions: [UploadCollisionSummary] = []
    public var blocked = 0
    public var lastCheckedAt: Date?
    public init(phase: SyncManagementPhase = .disabled) { self.phase = phase }
    public var hasPendingWork: Bool { queued + localPending + remotePending + unmatchedReceipts + blocked > 0 }
}
public protocol LibrarySyncManaging: Sendable {
    func state() async -> SyncManagementState
    func resume() async throws -> SyncManagementState
    func inspect() async throws -> SyncManagementState
    func create(enrolling: [UUID]) async throws -> SyncManagementState
    func join(enrolling: [UUID]) async throws -> SyncManagementState
    func previewUploadCollision(_ profileID: UUID) async throws -> UploadCollisionPreview
    func recoverUploadCollision(_ token: UploadCollisionToken) async throws -> SyncManagementState
    func synchronize() async throws -> SyncManagementState
    func refresh() async throws -> SyncManagementState
    func disable() async throws -> SyncManagementState
}
public protocol LibrarySyncTransport: Sendable {
    func start() async throws
    func synchronizeNow() async throws
    func refreshPending() async throws
    func status() async -> CloudSyncDriverStatus
    func stop() async
}
public typealias LibrarySyncTransportFactory = @Sendable (SyncOutboxStore, any SyncCandidateIngesting) -> any LibrarySyncTransport

public actor UnavailableLibrarySyncManager: LibrarySyncManaging {
    public init() {}
    public func state() -> SyncManagementState { SyncManagementState(phase: .unavailable) }
    public func resume() -> SyncManagementState { state() }
    public func inspect() throws -> SyncManagementState { throw SyncManagementIssue.unavailable }
    public func create(enrolling: [UUID]) throws -> SyncManagementState { throw SyncManagementIssue.unavailable }
    public func join(enrolling: [UUID]) throws -> SyncManagementState { throw SyncManagementIssue.unavailable }
    public func synchronize() throws -> SyncManagementState { throw SyncManagementIssue.unavailable }
    public func refresh() -> SyncManagementState { state() }
    public func disable() -> SyncManagementState { state() }
}

extension ProfileLibrary {
    func syncEnrollmentOptions(binding: LibrarySyncBinding?) throws -> [SyncEnrollmentOption] {
        let members = try syncMembershipRows()
        return try records().map { profile in
            let member = members.first { $0.profileID == profile.id }
            let kind: SyncEnrollmentKind = member == nil ? .available : (member?.binding == binding ? .joined : .otherSpace)
            return SyncEnrollmentOption(id: profile.id, name: profile.name, kind: kind)
        }
    }
}

// 不提供该能力的宿主保持不可用；正式与延迟管理器显式实现。
extension LibrarySyncManaging {
    public func previewUploadCollision(_ profileID: UUID) async throws -> UploadCollisionPreview { throw SyncManagementIssue.unavailable }
    public func recoverUploadCollision(_ token: UploadCollisionToken) async throws -> SyncManagementState { throw SyncManagementIssue.unavailable }
}
