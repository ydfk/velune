import Foundation
import SwiftData

public actor ProfileLibrary: NodeCollectionStoring {
    private let container: ModelContainer
    let context: ModelContext
    let files: ProfileFiles
    let secrets: any ProfileSecretStoring
    private let fetcher: any SubscriptionFetching
    let replicaIdentity: LibrarySyncReplicaIdentity
    let validator: any ProfileValidating
    private var lastServerIntervals: [UUID: Int] = [:]
    private var lastDeferredNotices: [UUID: String] = [:]

    public func serverUpdateIntervalHours(for id: UUID) -> Int? {
        lastServerIntervals[id]
    }

    public func takeDeferredNotice(for id: UUID) -> String? {
        lastDeferredNotices.removeValue(forKey: id)
    }

    public init(root: URL, secrets: any ProfileSecretStoring, fetcher: any SubscriptionFetching,
                validator: any ProfileValidating) throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let schema = Schema([StoredProfile.self, LibraryDeviceState.self, PendingProfileRemoval.self, StoredNodeCollection.self, StoredLibraryChange.self, StoredLibrarySyncMembership.self, StoredLibrarySyncExport.self, StoredLibrarySyncReplica.self, PendingCredentialCleanup.self, StoredLibrarySyncConflict.self])
        let configuration = ModelConfiguration(schema: schema, url: root.appendingPathComponent("library.sqlite"), cloudKitDatabase: .none)
        container = try ModelContainer(for: schema, configurations: [configuration])
        context = ModelContext(container)
        context.autosaveEnabled = false
        files = ProfileFiles(root: root)
        replicaIdentity = LibrarySyncReplicaIdentity(root: root)
        self.secrets = secrets
        self.fetcher = fetcher
        self.validator = validator
    }

    public func records() throws -> [ProfileRecord] {
        try entities().map { try $0.record() }.sorted {
            $0.order == $1.order ? $0.id.uuidString < $1.id.uuidString : $0.order < $1.order
        }
    }

    public func content(for id: UUID) throws -> Data {
        let profile = try entity(id)
        return try files.read(profile: id, revision: profile.revisionID, expectedDigest: profile.digest)
    }

    public func nodeCollection(for profileID: UUID) throws -> NodeCollectionSnapshot {
        _ = try entity(profileID)
        guard let stored = try nodeCollectionEntity(profileID) else { return NodeCollectionSnapshot(profileID: profileID) }
        guard stored.payload.count <= 1024 * 1024 else { throw NodeCollectionError.invalidContent }
        let snapshot = try JSONDecoder().decode(NodeCollectionSnapshot.self, from: stored.payload)
        guard snapshot.profileID == profileID else { throw NodeCollectionError.invalidContent }
        try snapshot.validate()
        return snapshot
    }

    @discardableResult
    public func updateNodeCollection(for profileID: UUID, edit: NodeCollectionEdit) throws -> NodeCollectionSnapshot {
        let previous = try nodeCollection(for: profileID)
        let next = try previous.applying(edit)
        guard next != previous else { return previous }
        let payload = try JSONEncoder().encode(next)
        guard payload.count <= 1024 * 1024 else { throw NodeCollectionError.invalidContent }
        if let stored = try nodeCollectionEntity(profileID) { stored.payload = payload }
        else { context.insert(StoredNodeCollection(profileID: profileID, payload: payload)) }
        try markSyncChange(profileID)
        try save()
        return next
    }

    func nodeCollectionEntity(_ profileID: UUID) throws -> StoredNodeCollection? {
        try context.fetch(FetchDescriptor<StoredNodeCollection>()).first { $0.profileID == profileID }
    }

    public func selectedProfileID() throws -> UUID? {
        try context.fetch(FetchDescriptor<LibraryDeviceState>()).first?.selectedProfileID
    }

    public func select(_ id: UUID?) throws {
        if let id { _ = try entity(id) }
        let state = try deviceState()
        state.selectedProfileID = id
        try save()
    }

    @discardableResult
    public func importLocal(name: String, content: Data, allowUnpreparedResources: Bool = false) async throws -> ProfileRecord {
        let name = try validatedName(name)
        let syncBinding = try activeSyncBinding()
        try await validateSourceContent(content, allowUnpreparedResources: allowUnpreparedResources)
        return try insert(name: name, content: content, source: nil, etag: nil, usage: nil, syncBinding: syncBinding)
    }

    @discardableResult
    public func importFile(_ url: URL, name: String? = nil, allowUnpreparedResources: Bool = false) async throws -> ProfileRecord {
        let content: Data
        do { content = try await LocalResourceFileReader.readCancellable(url, maximumBytes: SnapshotReader.maximumSize) }
        catch is CancellationError { throw CancellationError() }
        catch { throw ProfileLibraryError.fileUnavailable }
        return try await importLocal(name: name ?? url.deletingPathExtension().lastPathComponent, content: content, allowUnpreparedResources: allowUnpreparedResources)
    }

    public func addSubscription(
        name: String,
        url: URL,
        allowUnpreparedResources: Bool = false,
        fallbackToDeferredOnResourceError: Bool = false
    ) async throws -> ProfileRecord {
        let name = try validatedName(name)
        try validateSource(url)
        let syncBinding = try activeSyncBinding()
        let downloaded = try await fetcher.fetch(url, etag: nil)
        guard let content = downloaded.content else { throw ProfileLibraryError.invalidContent }
        var deferredNotice: String?
        do {
            try await validateSourceContent(content, allowUnpreparedResources: allowUnpreparedResources, scope: .downloaded)
        } catch let failure as any DeferredResourceFailure where fallbackToDeferredOnResourceError && !allowUnpreparedResources {
            // 对齐 Clash Mi：外部规则/Geo 暂时不可达时复用已拉取的订阅正文直接落盘，不触发二次拉取或阻断导入。
            try await validateSourceContent(content, allowUnpreparedResources: true, scope: .downloaded)
            deferredNotice = failure.deferredResourceSummary
        }
        let record = try insert(name: name, content: content, source: url, etag: downloaded.etag, usage: downloaded.usage, syncBinding: syncBinding)
        if let hours = downloaded.profileUpdateIntervalHours { lastServerIntervals[record.id] = hours }
        if let deferredNotice { lastDeferredNotices[record.id] = deferredNotice }
        return record
    }

    @discardableResult
    public func updateSubscription(_ id: UUID, force: Bool = false, expectedRevisionID: UUID? = nil,
                                   allowUnpreparedResources: Bool = false) async throws -> ProfileRecord {
        let original = try entity(id)
        guard original.source == ProfileSourceKind.subscription.rawValue else { throw ProfileLibraryError.notSubscription }
        let baseRevision = original.revisionID, baseDigest = original.digest
        guard expectedRevisionID == nil || expectedRevisionID == baseRevision else { throw ProfileLibraryError.revisionConflict }
        try Task.checkCancellation()
        let baseCredential = original.sourceCredentialID, baseKind = original.source
        let cachedIsValid = (try? files.read(profile: id, revision: baseRevision, expectedDigest: original.digest)) != nil
        let oldETag = force || !cachedIsValid ? nil : original.etag
        let source = try secrets.source(for: baseCredential ?? id)
        try validateSource(source)
        let downloaded = try await fetcher.fetch(source, etag: oldETag)
        try Task.checkCancellation()
        if let content = downloaded.content { try await validateSourceContent(content, allowUnpreparedResources: allowUnpreparedResources, scope: .downloaded) }
        let latest = try entity(id)
        // 网络请求期间可能发生编辑或删除，旧响应不能覆盖更新的版本。
        guard latest.revisionID == baseRevision, latest.digest == baseDigest, latest.sourceCredentialID == baseCredential, latest.source == baseKind else { throw ProfileLibraryError.revisionConflict }
        if let content = downloaded.content {
            let revision = UUID()
            let digest = try files.write(content, profile: id, revision: revision)
            latest.revisionID = revision
            latest.digest = digest
            latest.etag = downloaded.etag
            latest.updatedAt = Date()
            if let usage = downloaded.usage { latest.encodedUsage = try JSONEncoder().encode(usage) }
            do {
                try markSyncChange(id)
                try save()
            } catch {
                try? files.remove(profile: id, revision: revision)
                throw error
            }
        } else {
            guard oldETag != nil else { throw ProfileLibraryError.invalidContent }
            _ = try files.read(profile: id, revision: latest.revisionID, expectedDigest: latest.digest)
            latest.updatedAt = Date()
            if let etag = downloaded.etag { latest.etag = etag }
            if let usage = downloaded.usage { latest.encodedUsage = try JSONEncoder().encode(usage) }
            try save()
        }
        if let hours = downloaded.profileUpdateIntervalHours { lastServerIntervals[id] = hours }
        return try latest.record()
    }

    public func rename(_ id: UUID, to name: String) throws {
        let profile = try entity(id)
        let next = try validatedName(name)
        guard next != profile.name else { return }
        profile.name = next
        try markSyncChange(id)
        try save()
    }

    public func updateSubscriptionURL(_ id: UUID, to url: URL) throws {
        let profile = try entity(id)
        guard profile.source == ProfileSourceKind.subscription.rawValue else { throw ProfileLibraryError.notSubscription }
        try validateSource(url)
        let previousReference = profile.sourceCredentialID ?? id
        let newReference = try journalNewCredential(url)
        profile.sourceCredentialID = newReference
        profile.etag = nil
        try scheduleRetiredCredential(previousReference)
        try markSyncChange(id)
        try save()
    }

    public func reorder(_ ids: [UUID]) throws {
        let current = try entities()
        guard ids.count == current.count, Set(ids).count == ids.count, Set(ids) == Set(current.map(\.id)) else {
            throw ProfileLibraryError.revisionConflict
        }
        let positions = Dictionary(uniqueKeysWithValues: ids.enumerated().map { ($1, $0) })
        for profile in current where profile.order != positions[profile.id]! {
            profile.order = positions[profile.id]!
            try markSyncChange(profile.id)
        }
        try save()
    }

    @discardableResult
    public func duplicateAsLocal(_ id: UUID, name: String) throws -> ProfileRecord {
        let name = try validatedName(name)
        let content = try content(for: id)
        return try insert(name: name, content: content, source: nil, etag: nil, usage: nil, syncBinding: activeSyncBinding())
    }

    @discardableResult
    public func editLocal(_ id: UUID, content: Data, expectedRevisionID: UUID? = nil,
                          allowUnpreparedResources: Bool = false) async throws -> ProfileRecord {
        let original = try entity(id)
        guard original.source == ProfileSourceKind.local.rawValue else { throw ProfileLibraryError.remoteReadOnly }
        let baseRevision = original.revisionID, baseDigest = original.digest
        let baseKind = original.source, baseCredential = original.sourceCredentialID
        guard expectedRevisionID == nil || expectedRevisionID == baseRevision else { throw ProfileLibraryError.revisionConflict }
        try await validateSourceContent(content, allowUnpreparedResources: allowUnpreparedResources)
        let latest = try entity(id)
        guard latest.revisionID == baseRevision, latest.digest == baseDigest, latest.source == baseKind,
              latest.sourceCredentialID == baseCredential else { throw ProfileLibraryError.revisionConflict }
        let revision = UUID()
        let digest = try files.write(content, profile: id, revision: revision)
        latest.revisionID = revision
        latest.digest = digest
        latest.updatedAt = Date()
        do { try markSyncChange(id); try save() } catch {
            try? files.remove(profile: id, revision: revision)
            throw error
        }
        return try latest.record()
    }

    // 删除资料不操作 VPN 会话。凭据清理失败会保留持久化待办，以便下次重试。
    @discardableResult
    public func remove(_ id: UUID) throws -> Bool {
        let profile = try entity(id)
        let isSubscription = profile.source == ProfileSourceKind.subscription.rawValue
        let secretReference = profile.sourceCredentialID ?? id
        let state = try deviceState()
        if state.selectedProfileID == id { state.selectedProfileID = nil }
        if let collection = try nodeCollectionEntity(id) { context.delete(collection) }
        context.delete(profile)
        context.insert(PendingProfileRemoval(profileID: id, removeSecret: isSubscription, secretReferenceID: isSubscription ? secretReference : nil))
        try markSyncChange(id, deleted: true)
        try save()
        return try retryRemovalCleanup()
    }

    @discardableResult
    public func retryRemovalCleanup() throws -> Bool {
        let pending = try context.fetch(FetchDescriptor<PendingProfileRemoval>())
        for item in pending {
            if try context.fetch(FetchDescriptor<StoredProfile>()).contains(where: { $0.id == item.profileID }) {
                if item.removeSecret { try scheduleRetiredCredential(item.secretReferenceID ?? item.profileID) }
                context.delete(item)
                continue
            }
            var completed = true
            if item.removeSecret {
                do { try secrets.removeSource(for: item.secretReferenceID ?? item.profileID) } catch { completed = false }
            }
            do { try files.removeProfile(item.profileID) } catch { completed = false }
            if completed { context.delete(item) }
        }
        try save()
        let credentialsClean = try retryCredentialCleanup()
        return try context.fetchCount(FetchDescriptor<PendingProfileRemoval>()) == 0 && credentialsClean
    }

    private func insert(name: String, content: Data, source: URL?, etag: String?, usage: SubscriptionUsage?, syncBinding: LibrarySyncBinding?) throws -> ProfileRecord {
        let record = ProfileRecord(
            id: UUID(), name: name, source: source == nil ? .local : .subscription,
            revisionID: UUID(), updatedAt: Date(), order: (try entities().map(\.order).max() ?? -1) + 1, usage: usage
        )
        let digest = try files.write(content, profile: record.id, revision: record.revisionID)
        do {
            if let source { try secrets.saveSource(source, for: record.id) }
            let entity = try StoredProfile(record: record, digest: digest, etag: etag)
            context.insert(entity)
            try markSyncChange(record.id)
            try attachNewProfileToSyncScope(record.id, binding: syncBinding)
            try save()
        } catch {
            context.rollback()
            try? files.remove(profile: record.id, revision: record.revisionID)
            if source != nil {
                do { try secrets.removeSource(for: record.id) } catch {
                    context.insert(PendingProfileRemoval(profileID: record.id, removeSecret: true))
                    try save()
                }
            }
            throw error
        }
        return record
    }

    // 标记与资料修改使用同一 SwiftData 提交；不在此处读取钥匙串或等待云端。
    func markSyncChange(_ id: UUID, deleted: Bool = false) throws {
        do {
            if let stored = try syncChange(id) { stored.changeID = UUID(); stored.isTombstone = deleted }
            else { context.insert(StoredLibraryChange(profileID: id, deleted: deleted)) }
        } catch { context.rollback(); throw error }
    }

    func syncChange(_ id: UUID) throws -> StoredLibraryChange? {
        try context.fetch(FetchDescriptor<StoredLibraryChange>()).first { $0.profileID == id }
    }

    public func pendingSyncChanges() throws -> [LibraryChangeToken] {
        try context.fetch(FetchDescriptor<StoredLibraryChange>()).map(\.token)
            .sorted { $0.profileID.uuidString < $1.profileID.uuidString }
    }

    // 为升级前的现有资料补记待办；只在明确加入同步空间时调用，不改变当前选择。
    public func stageExistingProfilesForSync() throws {
        do {
            for profile in try entities() where try syncChange(profile.id) == nil {
                context.insert(StoredLibraryChange(profileID: profile.id, deleted: false))
            }
            try save()
        } catch { context.rollback(); throw error }
    }

    public func exportSyncChange(_ token: LibraryChangeToken) throws -> LibrarySyncExport {
        guard try syncChange(token.profileID)?.token == token else { throw ProfileLibraryError.revisionConflict }
        if token.deleted { return LibrarySyncExport(token: token, document: nil) }
        return LibrarySyncExport(token: token, document: try currentSyncDocument(for: token.profileID))
    }

    func currentSyncDocument(for id: UUID) throws -> LibrarySyncDocument {
        let profile = try entity(id), record = try profile.record()
        let source: URL?
        if record.source == .subscription {
            source = try secrets.source(for: profile.sourceCredentialID ?? id)
            try validateSource(source!)
        } else { source = nil }
        return LibrarySyncDocument(schemaVersion: 1, profileID: id, name: record.name,
            source: record.source, sourceRevisionID: record.revisionID, yaml: try content(for: id),
            subscriptionURL: source, order: record.order, collection: try nodeCollection(for: id))
    }

    // 必须收到云端确认后调用；旧上传回执不能清除其后发生的本地编辑。
    @discardableResult
    public func acknowledgeSyncChange(_ token: LibraryChangeToken) throws -> Bool {
        guard try syncMembershipEntity(token.profileID) == nil else { throw LibrarySyncError.scopedAcknowledgementRequired }
        guard let stored = try syncChange(token.profileID), stored.token == token else { return false }
        context.delete(stored)
        try save()
        return true
    }

    private func validateSourceContent(_ content: Data, allowUnpreparedResources: Bool,
                                       scope: ConfigurationIssue.SourceScope = .submitted) async throws {
        do {
            guard allowUnpreparedResources else { try await validate(content); return }
            guard !content.isEmpty, content.count <= SnapshotReader.maximumSize else { throw ProfileLibraryError.invalidContent }
            guard let offline = validator as? any BackupProfileValidating else { throw ProfileLibraryError.deferredValidationUnavailable }
            try Task.checkCancellation()
            _ = try await offline.validateForBackupRestore(content)
            try Task.checkCancellation()
        } catch let issue as ConfigurationIssue { throw issue.scoped(scope) }
    }

    func validate(_ content: Data) async throws {
        guard !content.isEmpty, content.count <= SnapshotReader.maximumSize else { throw ProfileLibraryError.invalidContent }
        try Task.checkCancellation()
        try await validator.validate(content)
        try Task.checkCancellation()
    }

    private func validatedName(_ name: String) throws -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 120 else { throw ProfileLibraryError.invalidName }
        return trimmed
    }

    private func validateSource(_ url: URL) throws { try SubscriptionAddress.validate(url) }

    private func entities() throws -> [StoredProfile] { try context.fetch(FetchDescriptor<StoredProfile>()) }

    func entity(_ id: UUID) throws -> StoredProfile {
        guard let found = try entities().first(where: { $0.id == id }) else { throw ProfileLibraryError.notFound }
        return found
    }

    func deviceState() throws -> LibraryDeviceState {
        if let state = try context.fetch(FetchDescriptor<LibraryDeviceState>()).first { return state }
        let state = LibraryDeviceState()
        context.insert(state)
        return state
    }

    func save() throws {
        do { try context.save() } catch { context.rollback(); throw ProfileLibraryError.corruptStore }
    }
}
