import Foundation
import SwiftData

extension ProfileLibrary {
    @discardableResult
    public func retryCredentialCleanup() throws -> Bool {
        let profiles = try context.fetch(FetchDescriptor<StoredProfile>())
        let used = Set(profiles.filter { $0.source == ProfileSourceKind.subscription.rawValue }.map { $0.sourceCredentialID ?? $0.id })
        let pending = try context.fetch(FetchDescriptor<PendingCredentialCleanup>())
        for item in pending {
            if used.contains(item.referenceID) { context.delete(item); continue }
            do { try secrets.removeSource(for: item.referenceID); context.delete(item) }
            catch { continue }
        }
        try save()
        return try context.fetchCount(FetchDescriptor<PendingCredentialCleanup>()) == 0
    }
    func journalNewCredential(_ source: URL) throws -> UUID {
        let reference = UUID()
        context.insert(PendingCredentialCleanup(referenceID: reference))
        try save()
        try secrets.saveSource(source, for: reference)
        return reference
    }
    func scheduleRetiredCredential(_ reference: UUID) throws {
        let pending = try context.fetch(FetchDescriptor<PendingCredentialCleanup>())
        if !pending.contains(where: { $0.referenceID == reference }) { context.insert(PendingCredentialCleanup(referenceID: reference)) }
    }
}
