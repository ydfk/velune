import Foundation
import SwiftData

public struct ConflictRecoveryToken: Equatable, Sendable {
    public let copyID: UUID
    public let sourceRevisionID: UUID
    public let name: String
    public let collectionRevisionID: UUID?
}
public struct ConflictRecoverySummary: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let originProfileID: UUID
    public let name: String
    public let originName: String?
    public let originRevisionID: UUID?
    public let originCollectionRevisionID: UUID?
    public let retained: Bool
    public let token: ConflictRecoveryToken
}
public struct ConflictRecoveryPreview: Sendable {
    public let summary: ConflictRecoverySummary
    public let copyYAML: Data
    public let currentYAML: Data?
    public let copyCollection: NodeCollectionSnapshot
    public let currentCollection: NodeCollectionSnapshot?
    public let currentReadFailed: Bool
}

extension ProfileLibrary {
    public func conflictRecoveries() throws -> [ConflictRecoverySummary] {
        let profiles = try records(), members = try syncMembershipRows(), changes = try pendingSyncChanges()
        return try conflictRows().compactMap { row in
            guard let copy = profiles.first(where: { $0.id == row.copyID }) else { return nil }
            let collection = try nodeCollection(for: copy.id)
            let retained = row.handledAt != nil || members.first(where: { $0.profileID == copy.id })?.acknowledgedRevisionID != nil || changes.contains(where: { $0.profileID == copy.id && !$0.deleted })
            let origin = profiles.first(where: { $0.id == row.originProfileID })
            let originCollection = origin.flatMap { try? nodeCollection(for: $0.id) }
            return ConflictRecoverySummary(id: copy.id, originProfileID: row.originProfileID, name: copy.name,
                originName: origin?.name, originRevisionID: origin?.revisionID, originCollectionRevisionID: originCollection?.revisionID, retained: retained,
                token: ConflictRecoveryToken(copyID: copy.id, sourceRevisionID: copy.revisionID, name: copy.name, collectionRevisionID: collection.revisionID))
        }.sorted { $0.retained == $1.retained ? $0.name.localizedStandardCompare($1.name) == .orderedAscending : !$0.retained }
    }
    public func conflictRecoveryPreview(_ id: UUID) throws -> ConflictRecoveryPreview {
        guard let summary = try conflictRecoveries().first(where: { $0.id == id }) else { throw ProfileLibraryError.notFound }
        let copy = try content(for: id)
        let copyCollection = try nodeCollection(for: id)
        let hasCurrent = try records().contains(where: { $0.id == summary.originProfileID })
        var current: Data?, currentCollection: NodeCollectionSnapshot?, failed = false
        if hasCurrent {
            do {
                current = try content(for: summary.originProfileID)
                currentCollection = try nodeCollection(for: summary.originProfileID)
            } catch { failed = true }
        }
        return ConflictRecoveryPreview(summary: summary, copyYAML: copy, currentYAML: current,
            copyCollection: copyCollection, currentCollection: currentCollection, currentReadFailed: failed)
    }
    @discardableResult
    public func retainConflictRecovery(_ expected: ConflictRecoveryToken, name: String) throws -> ProfileRecord {
        guard let recovery = try conflictRows().first(where: { $0.copyID == expected.copyID }) else { throw ProfileLibraryError.notFound }
        let profile = try entity(expected.copyID)
        if recovery.handledAt != nil { return try profile.record() }
        let collection = try nodeCollection(for: profile.id)
        guard profile.revisionID == expected.sourceRevisionID, profile.name == expected.name,
              collection.revisionID == expected.collectionRevisionID,
              profile.source == ProfileSourceKind.local.rawValue else { throw ProfileLibraryError.revisionConflict }
        _ = try content(for: profile.id)
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 120 else { throw ProfileLibraryError.invalidName }
        // 保留同一个副本 ID，接续原有因果上下文；不改原资料、选择或运行快照。
        profile.name = trimmed; recovery.handledAt = Date()
        try markSyncChange(profile.id)
        try save()
        return try profile.record()
    }
}
