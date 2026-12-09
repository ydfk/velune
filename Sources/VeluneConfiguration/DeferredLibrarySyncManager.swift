import Foundation

// 未同意且未启用的启动不创建 CloudKit 对象；只有显式检查或恢复已有同意才解析工厂。
public actor DeferredLibrarySyncManager: LibrarySyncManaging {
    private let library: ProfileLibrary
    private let make: @Sendable () -> any LibrarySyncManaging
    private var generation: UInt64 = 0
    private var stopping = false
    private var resolved: (any LibrarySyncManaging)?
    public init(library: ProfileLibrary, make: @escaping @Sendable () -> any LibrarySyncManaging) { self.library = library; self.make = make }
    private func manager() throws -> any LibrarySyncManaging {
        try Task.checkCancellation()
        guard !stopping else { throw CancellationError() }
        if let resolved { return resolved }
        let result = make(); resolved = result; return result
    }
    public func state() async -> SyncManagementState { await resolved?.state() ?? SyncManagementState() }
    public func resume() async throws -> SyncManagementState {
        let token = generation
        try Task.checkCancellation()
        guard try await library.activeSyncBinding() != nil else { return await state() }
        guard token == generation else { throw CancellationError() }
        return try await manager().resume()
    }
    public func inspect() async throws -> SyncManagementState { try await manager().inspect() }
    public func create(enrolling: [UUID]) async throws -> SyncManagementState { try await manager().create(enrolling: enrolling) }
    public func join(enrolling: [UUID]) async throws -> SyncManagementState { try await manager().join(enrolling: enrolling) }
    public func previewUploadCollision(_ profileID: UUID) async throws -> UploadCollisionPreview {
        guard let resolved, !stopping else { throw SyncManagementIssue.unavailable }
        return try await resolved.previewUploadCollision(profileID)
    }
    public func recoverUploadCollision(_ token: UploadCollisionToken) async throws -> SyncManagementState {
        guard let resolved, !stopping else { throw SyncManagementIssue.unavailable }
        return try await resolved.recoverUploadCollision(token)
    }
    public func synchronize() async throws -> SyncManagementState { try await manager().synchronize() }
    public func refresh() async throws -> SyncManagementState {
        if let resolved { return try await resolved.refresh() }
        return await state()
    }
    public func disable() async throws -> SyncManagementState {
        guard !stopping else { throw SyncManagementIssue.busy }
        stopping = true; generation &+= 1
        defer { stopping = false }
        if let resolved { return try await resolved.disable() }
        if let binding = try await library.activeSyncBinding() { try await library.disableSyncScope(expected: binding) }
        return SyncManagementState()
    }
}
