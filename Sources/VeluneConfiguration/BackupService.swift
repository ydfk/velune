import Foundation

public struct BackupSources: Sendable {
    public let profiles: [ProfileRecord]
    public let activeBinding: LibrarySyncBinding?
}

public actor BackupService {
    private let library: ProfileLibrary
    private var operation: UUID?
    public init(library: ProfileLibrary) { self.library = library }
    public func sources() async throws -> BackupSources {
        BackupSources(profiles: try await library.records(), activeBinding: try await library.activeSyncBinding())
    }
    public func export(selecting ids: Set<UUID>, password: String) async throws -> Data {
        try begin(); defer { operation = nil }
        let archive = try await library.backupArchive(selecting: ids)
        let worker = Task.detached {
            try Task.checkCancellation()
            var plaintext = try archive.encoded()
            defer { plaintext.resetBytes(in: 0..<plaintext.count) }
            return try BackupCipher.seal(plaintext, password: password)
        }
        return try await withTaskCancellationHandler {
            let result = try await worker.value
            try Task.checkCancellation(); return result
        } onCancel: { worker.cancel() }
    }
    public func read(_ url: URL, password: String) async throws -> BackupArchive {
        try begin(); defer { operation = nil }
        let access = BackupFileAccess(url: url)
        let worker = Task.detached {
            let file = try access.read()
            var plaintext = try BackupCipher.open(file, password: password)
            defer { plaintext.resetBytes(in: 0..<plaintext.count) }
            try Task.checkCancellation()
            return try BackupArchive.decode(plaintext)
        }
        return try await withTaskCancellationHandler {
            let result = try await worker.value
            try Task.checkCancellation(); return result
        } onCancel: { access.cancel(); worker.cancel() }
    }
    public func restore(_ archive: BackupArchive, selecting ids: Set<UUID>, joinCurrentSync: Bool, expectedBinding: LibrarySyncBinding?) async throws -> BackupRestoreResult {
        try begin(); defer { operation = nil }
        let request = try BackupRestoreRequest(archive: archive, selectedIDs: ids, joinCurrentSync: joinCurrentSync, expectedBinding: expectedBinding)
        return try await library.restoreBackup(request)
    }
    private func begin() throws {
        try Task.checkCancellation()
        guard operation == nil else { throw BackupError.busy }
        operation = UUID()
    }
}
