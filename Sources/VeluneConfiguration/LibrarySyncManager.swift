import CloudKit
import Foundation
#if SWIFT_PACKAGE
import VeluneSync
#endif

public actor LibrarySyncManager: LibrarySyncManaging {
    private let library: ProfileLibrary
    private let bootstrap: SyncBootstrapCoordinator
    private let root: URL
    private let factory: LibrarySyncTransportFactory
    private var snapshot = SyncManagementState()
    private var opened: OpenedSyncSpace?
    private var session: LibrarySyncSession?
    private var generation: UInt64 = 0
    private var operation: UUID?
    private var stopping = false
    private var drain: CheckedContinuation<Void, Never>?

    public init(library: ProfileLibrary, bootstrap: SyncBootstrapCoordinator, root: URL, transportFactory: @escaping LibrarySyncTransportFactory) {
        self.library = library; self.bootstrap = bootstrap; self.root = root; factory = transportFactory
    }
    public func state() -> SyncManagementState { snapshot }
    public func resume() async throws -> SyncManagementState {
        guard try await library.activeSyncBinding() != nil else { return snapshot }
        return try await inspect()
    }
    public func inspect() async throws -> SyncManagementState {
        try await perform {
            let old = self.session; self.session = nil
            await old?.stop()
            let result = try await self.bootstrap.inspect()
            return try await self.resolve(result, enrolling: nil)
        }
    }
    public func create(enrolling: [UUID]) async throws -> SyncManagementState {
        guard snapshot.phase == .needsCreation else { throw SyncManagementIssue.invalidData }
        return try await perform {
            let result = try await self.bootstrap.create()
            return try await self.resolve(result, enrolling: enrolling)
        }
    }
    public func join(enrolling: [UUID]) async throws -> SyncManagementState {
        guard let opened, snapshot.phase == .readyToJoin || snapshot.phase == .enabled else { throw SyncManagementIssue.invalidData }
        return try await perform { try await self.activate(opened, enrolling: enrolling) }
    }
    public func previewUploadCollision(_ profileID: UUID) async throws -> UploadCollisionPreview {
        var preview: UploadCollisionPreview?
        _ = try await perform {
            guard let session = self.session else { throw SyncManagementIssue.invalidData }
            preview = try await session.previewUploadCollision(profileID)
            var result = self.snapshot
            if result.issue == .stalePreview { result.issue = .conflict }
            return result
        }
        guard let preview else { throw SyncManagementIssue.invalidData }
        return preview
    }
    public func recoverUploadCollision(_ token: UploadCollisionToken) async throws -> SyncManagementState {
        try await perform {
            guard let session = self.session else { throw SyncManagementIssue.invalidData }
            var result = try await session.run(recovering: token)
            result.lastCheckedAt = self.snapshot.lastCheckedAt
            result.profiles = try await self.library.syncEnrollmentOptions(binding: self.opened.map(LibrarySyncBinding.init))
            return result
        }
    }
    public func synchronize() async throws -> SyncManagementState {
        try await perform {
            guard let session = self.session else { throw SyncManagementIssue.invalidData }
            var result = try await session.run(network: true)
            result.profiles = self.snapshot.profiles
            return result
        }
    }
    public func refresh() async throws -> SyncManagementState {
        if operation != nil || stopping { return snapshot }
        guard let session else { return snapshot }
        return try await perform {
            var result = try await session.run()
            result.lastCheckedAt = self.snapshot.lastCheckedAt
            result.profiles = try await self.library.syncEnrollmentOptions(binding: self.opened.map(LibrarySyncBinding.init))
            return result
        }
    }
    public func disable() async throws -> SyncManagementState {
        guard !stopping else { throw SyncManagementIssue.busy }
        stopping = true; generation &+= 1
        defer { stopping = false }
        await bootstrap.invalidate()
        let old = session; session = nil
        await old?.stop()
        if operation != nil { await withCheckedContinuation { drain = $0 } }
        do {
            if let binding = try await library.activeSyncBinding() { try await library.disableSyncScope(expected: binding) }
            opened = nil; snapshot = SyncManagementState()
            return snapshot
        } catch {
            snapshot.issue = Self.classify(error)
            throw error
        }
    }

    private func resolve(_ result: SyncBootstrapResult, enrolling: [UUID]?) async throws -> SyncManagementState {
        let token = generation
        try check(token)
        let active = try await library.activeSyncBinding()
        try check(token)
        switch result {
        case .unconfigured(let account):
            if let active, active.accountStorageID == account.storageID { throw SyncManagementIssue.spaceMissing }
            if let active { try await library.disableSyncScope(expected: active) }
            opened = nil
            var value = SyncManagementState(phase: .needsCreation)
            value.profiles = try await library.syncEnrollmentOptions(binding: nil)
            return value
        case .waitingForKey(let account, let descriptor):
            if let active, active.accountStorageID != account.storageID || active.spaceID != descriptor.spaceID { try await library.disableSyncScope(expected: active) }
            opened = nil
            return SyncManagementState(phase: .waitingForKey)
        case .ready(let opened):
            self.opened = opened
            let binding = LibrarySyncBinding(opened)
            if let enrolling { return try await activate(opened, enrolling: enrolling) }
            if active == binding { return try await activate(opened, enrolling: []) }
            if let active { try await library.disableSyncScope(expected: active) }
            var value = SyncManagementState(phase: .readyToJoin)
            value.profiles = try await library.syncEnrollmentOptions(binding: binding)
            return value
        }
    }
    private func activate(_ opened: OpenedSyncSpace, enrolling: [UUID]) async throws -> SyncManagementState {
        let token = generation
        try check(token)
        try await library.enableSyncScope(opened, enrolling: enrolling)
        try check(token)
        snapshot.phase = .enabled
        snapshot.profiles = try await library.syncEnrollmentOptions(binding: LibrarySyncBinding(opened))
        try check(token)
        let old = session; session = nil
        await old?.stop()
        try check(token)
        let next = try LibrarySyncSession(library: library, root: root, opened: opened, factory: factory)
        session = next
        var value = try await next.run(start: true)
        try check(token)
        value.profiles = try await library.syncEnrollmentOptions(binding: LibrarySyncBinding(opened))
        return value
    }
    private func perform(_ action: () async throws -> SyncManagementState) async throws -> SyncManagementState {
        try Task.checkCancellation()
        guard operation == nil, !stopping else { throw SyncManagementIssue.busy }
        let id = UUID(), token = generation
        operation = id
        defer { if operation == id { operation = nil; drain?.resume(); drain = nil } }
        do {
            let result = try await action()
            try check(token)
            snapshot = result
            return result
        } catch {
            if generation == token { snapshot.issue = Self.classify(error) }
            throw error
        }
    }
    private func check(_ token: UInt64) throws {
        try Task.checkCancellation()
        guard token == generation, !stopping else { throw CancellationError() }
    }
    private static func classify(_ error: any Error) -> SyncManagementIssue {
        if let issue = error as? SyncManagementIssue { return issue }
        if let issue = error as? SyncBootstrapError {
            switch issue {
            case .invalidAccount: return .accountUnavailable
            case .accountChanged: return .accountChanged
            case .keyMismatch: return .keyMismatch
            default: return .invalidData
            }
        }
        if let issue = error as? CloudSyncIssue { return LibrarySyncSession.issue(issue) }
        if error is SyncKeychainError { return .keyUnavailable }
        if let error = error as? LibrarySyncError {
            switch error {
            case .legacyCausalContext: return .legacyData
            case .queueFull: return .queueFull
            case .busy: return .busy
            case .scopeDisabled, .belongsToAnotherScope: return .accountChanged
            default: return .invalidData
            }
        }
        if let error = error as? ProfileLibraryError {
            if case .revisionConflict = error { return .stalePreview }
            switch error {
            case .invalidContent, .invalidName, .invalidSource: return .invalidData
            case .credentialsUnavailable, .sourceCredentialsMissing: return .keyUnavailable
            default: return .storage
            }
        }
        if let error = error as? SyncStoreError {
            switch error { case .budgetExceeded: return .queueFull; default: return .storage }
        }
        if error is SyncPayloadError || error is DecodingError || error is NodeCollectionError { return .invalidData }
        if error is CocoaError { return .storage }
        if let error = error as? CKError {
            switch error.code { case .notAuthenticated: return .accountUnavailable; case .quotaExceeded: return .quota; default: return .network }
        }
        return .network
    }
}
