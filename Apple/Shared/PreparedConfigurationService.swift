import Foundation

private struct BuildCoalescingKey: Hashable {
    let profileID: UUID
    let sourceRevisionID: UUID
    let target: RuntimeTarget
    let coreSettingsDigest: String
    let force: Bool
}

// 长时间下载前记录代次，旧请求不能在较新的准备完成后发布缓存。
// 明确拆开纯本地只读入口（inspectReadiness / readySnapshot）与会下载编译的构建入口（buildAndPublish）。
actor PreparedConfigurationService: ProfilePreparationProviding, ProfileResourceProviding, PreparedRuleProviding, LocalResourceProviding {
    private let library: ProfileLibrary
    private let preparer: CoreConfigurationPreparer
    private let ruleReads = PreparedRuleReadQueue()
    private let attachments: LocalResourceAttachmentStore
    private let cache: PreparedProfileCache
    private var lastRequirements: (binding: LocalResourceAttachmentBinding, values: [LocalResourceRequirement])?
    private let directory: URL
    private var generations: [UUID: UUID] = [:]
    private var inFlightBuilds: [BuildCoalescingKey: Task<PreparationOutcome, any Error>] = [:]
    private let now: @Sendable () -> Date
    private let coreSettingsProvider: @Sendable () -> CoreSettings

    init(
        library: ProfileLibrary,
        directory: URL,
        fetcher: any ResourceFetching = SubscriptionDownloader(),
        executor: any CoreOperationExecuting = InProcessCoreExecutor(),
        geoBaseline: any GeoBaselineProviding = GeoBaselineStore(),
        coreSettingsProvider: @escaping @Sendable () -> CoreSettings = { CoreSettingsStore.load() },
        now: @escaping @Sendable () -> Date = { Date() }
    ) throws {
        self.library = library
        self.directory = directory
        self.coreSettingsProvider = coreSettingsProvider
        self.now = now
        preparer = try CoreConfigurationPreparer(directory: directory.appendingPathComponent("work"),
                                                 fetcher: fetcher, executor: executor, geoBaseline: geoBaseline)
        cache = PreparedProfileCache(root: directory.appendingPathComponent("cache"))
        attachments = LocalResourceAttachmentStore(root: directory.appendingPathComponent("attachments"))
    }

    // MARK: - 纯只读快速连接路径（零下载、零编译、零目录构建）

    func inspectReadiness(_ profileID: UUID, target: RuntimeTarget = .appleTunnel) async -> ProfileReadiness {
        do {
            let (record, source) = try await input(profileID)
            let context = try await localContext(record, source: source)
            if !context.requirements.isEmpty, context.state.matchingRevisionID == nil {
                return ProfileReadiness(profileID: profileID, target: target, state: .missingAttachment)
            }
            let activeSettings = coreSettingsProvider()
            let result = await cache.loadRuntimeBuild(
                profileID: record.id,
                sourceRevisionID: record.revisionID,
                source: source,
                localAttachmentRevisionID: context.state.matchingRevisionID,
                target: target,
                coreSettingsDigest: activeSettings.digest,
                now: now(),
                maxFreshAge: 3600
            )
            switch result {
            case .hit(let build):
                return ProfileReadiness(
                    profileID: profileID,
                    target: target,
                    state: build.isStale ? .readyStale : .ready,
                    snapshotRevisionID: build.snapshotRevisionID,
                    preparedAt: build.preparedAt,
                    resourceCount: build.resourceCount,
                    resourceBytes: build.resourceTotalBytes,
                    report: build.report
                )
            case .missing:
                return ProfileReadiness(profileID: profileID, target: target, state: .missing)
            case .versionMismatch:
                return ProfileReadiness(profileID: profileID, target: target, state: .versionMismatch)
            case .corrupted:
                return ProfileReadiness(profileID: profileID, target: target, state: .corrupted)
            }
        } catch {
            return ProfileReadiness(profileID: profileID, target: target, state: .corrupted)
        }
    }

    /// 供连接路径直接读取已发布的不可变运行版本；即使超过 1 小时仍立即返回，由调用方决定是否后台刷新。
    func readySnapshot(_ profileID: UUID, target: RuntimeTarget = .appleTunnel) async throws -> ReadyRuntimeBuild {
        let (record, source) = try await input(profileID)
        let context = try await localContext(record, source: source)
        guard context.requirements.isEmpty || context.state.matchingRevisionID != nil else {
            throw ResourcePreparationError.missingAttachment
        }
        let activeSettings = coreSettingsProvider()
        let result = await cache.loadRuntimeBuild(
            profileID: record.id,
            sourceRevisionID: record.revisionID,
            source: source,
            localAttachmentRevisionID: context.state.matchingRevisionID,
            target: target,
            coreSettingsDigest: activeSettings.digest,
            now: now(),
            maxFreshAge: 3600
        )
        try await checkRevision(record)
        try await checkAttachments(context)
        switch result {
        case .hit(let build): return build
        case .missing: throw PreparationCacheError.missing
        case .versionMismatch: throw PreparationCacheError.versionMismatch
        case .corrupted: throw PreparationCacheError.corrupted
        }
    }

    func cachedProfile(_ profileID: UUID) async throws -> PreparedProfile? {
        try await cachedProfile(profileID, target: .appleTunnel)
    }

    func cachedProfile(_ profileID: UUID, target: RuntimeTarget) async throws -> PreparedProfile? {
        let (record, source) = try await input(profileID)
        let context = try await localContext(record, source: source)
        return try await prepared(record, source: source, context: context, target: target)
    }

    // MARK: - 独立构建与原子发布（含同输入去重）

    func prepareProfile(_ profileID: UUID, force: Bool = false) async throws -> PreparationOutcome {
        try await buildAndPublish(profileID, target: .appleTunnel, force: force)
    }

    func buildAndPublish(
        _ profileID: UUID,
        target: RuntimeTarget = .appleTunnel,
        force: Bool = false,
        progress: (@Sendable (PreparationProgress) -> Void)? = nil
    ) async throws -> PreparationOutcome {
        let (record, _) = try await input(profileID)
        let activeSettings = coreSettingsProvider()
        let key = BuildCoalescingKey(profileID: profileID, sourceRevisionID: record.revisionID, target: target, coreSettingsDigest: activeSettings.digest, force: force)
        if let existing = inFlightBuilds[key] {
            return try await existing.value
        }
        let task = Task<PreparationOutcome, any Error> { [self] in
            try await self.prepare(profileID, force: force, expectedSourceRevision: record.revisionID, target: target, coreSettings: activeSettings, progress: progress)
        }
        inFlightBuilds[key] = task
        defer { inFlightBuilds.removeValue(forKey: key) }
        return try await task.value
    }

    /// 离线目录损坏或缺失时独立再生，不影响主运行版本。
    func rebuildCatalogIfNeeded(_ profileID: UUID, target: RuntimeTarget = .appleTunnel) async throws -> OfflineNodeCatalog? {
        let (record, source) = try await input(profileID)
        let context = try await localContext(record, source: source)
        guard let existing = try await prepared(record, source: source, context: context, target: target) else {
            return nil
        }
        if let catalog = existing.catalog { return catalog }
        let result = await buildCatalog(existing.snapshot.yaml, resources: existing.snapshot.resources)
        guard let catalog = result.0 else { return nil }
        try await cache.updateCatalog(
            profileID: record.id,
            sourceRevisionID: record.revisionID,
            source: source,
            localAttachmentRevisionID: context.state.matchingRevisionID,
            target: target,
            catalog: catalog
        )
        return catalog
    }

    private func prepare(
        _ profileID: UUID,
        force: Bool,
        expectedSourceRevision: UUID?,
        target: RuntimeTarget,
        coreSettings: CoreSettings? = nil,
        progress: (@Sendable (PreparationProgress) -> Void)? = nil
    ) async throws -> PreparationOutcome {
        let activeSettings = coreSettings ?? coreSettingsProvider()
        var checkedInput: (ProfileRecord, Data)?
        if let expectedSourceRevision {
            let previousGeneration = generations[profileID]
            let candidate = try await input(profileID)
            guard candidate.0.revisionID == expectedSourceRevision else { throw ProfileLibraryError.revisionConflict }
            // 旧版本请求不能先抢代次再失败，也不能覆盖其校验期间启动的新任务。
            guard generations[profileID] == previousGeneration else { throw CancellationError() }
            checkedInput = candidate
        }
        let ticket = UUID()
        generations[profileID] = ticket
        defer { if generations[profileID] == ticket { generations.removeValue(forKey: profileID) } }
        let record: ProfileRecord, source: Data
        if let checkedInput { (record, source) = checkedInput }
        else { (record, source) = try await input(profileID) }
        let context = try await localContext(record, source: source)
        try await requireCurrent(record, ticket: ticket, context: context)
        let previous: PreparedProfile?
        do { previous = try await prepared(record, source: source, context: context, target: target) }
        catch { previous = nil }
        var previousIsCompatibleRuntimeHit = false
        if let previous {
            let matchesSettings = await cache.loadRuntimeBuild(
                profileID: record.id,
                sourceRevisionID: record.revisionID,
                source: source,
                localAttachmentRevisionID: context.state.matchingRevisionID,
                target: target,
                coreSettingsDigest: activeSettings.digest,
                now: now(),
                maxFreshAge: 3600
            )
            if case .hit(let build) = matchesSettings {
                previousIsCompatibleRuntimeHit = true
                if !force, !build.isStale {
                    try await requireCurrent(record, ticket: ticket, context: context)
                    return PreparationOutcome(profile: previous)
                }
            }
        }
        do {
            let stored = try await attachments.load(for: context.state.binding)
            guard stored?.revisionID == context.state.matchingRevisionID else { throw ProfileResourceFailure.attachmentChanged }
            let files = try LocalResourceRequirement.matching(stored?.resources ?? [], requirements: context.requirements, requireComplete: true)
            let compiled: PreparedConfiguration
            if !force, files.isEmpty, let verified = await ImportPreparation.current?.take(matching: source) {
                await preparer.seedCachedHTTPPayloads(verified.compiled.rawHTTPPayloads)
                if verified.target == target, verified.coreSettingsDigest == activeSettings.digest {
                    compiled = verified.compiled
                } else {
                    compiled = try await preparer.prepare(
                        source,
                        localResources: files,
                        target: target,
                        coreSettings: activeSettings,
                        preferCachedHTTPResources: true,
                        progress: progress
                    )
                }
            } else {
                compiled = try await preparer.prepare(
                    source,
                    localResources: files,
                    target: target,
                    coreSettings: activeSettings,
                    preferCachedHTTPResources: !force,
                    progress: progress
                )
            }
            try await requireCurrent(record, ticket: ticket, context: context)
            // 目录构建独立执行，失败只影响离线预览，不阻挡运行版本发布。
            let catalogResult = await buildCatalog(compiled.yaml, resources: compiled.resources)
            try await requireCurrent(record, ticket: ticket, context: context)
            progress?(.publishing)
            let saved = try await cache.save(
                profileID: profileID,
                sourceRevisionID: record.revisionID,
                source: source,
                yaml: compiled.yaml,
                resources: compiled.resources,
                catalog: catalogResult.0,
                catalogAvailability: catalogResult.1,
                preparedAt: now(),
                localAttachmentRevisionID: context.state.matchingRevisionID,
                target: target,
                adaptationReport: compiled.adaptationReport,
                coreSettingsDigest: activeSettings.digest,
                validatePublication: { try await self.requireCurrent(record, ticket: ticket, context: context) }
            )
            try await requireCurrent(record, ticket: ticket, context: context)
            return PreparationOutcome(profile: saved)
        } catch is CancellationError { throw CancellationError() }
        catch {
            try await requireCurrent(record, ticket: ticket, context: context)
            // 仅当旧快照在当前 target / adapterVersion / coreSettingsDigest 下仍可直接加载时才允许容错回退，
            // 避免返回不兼容的旧快照而在连接阶段二次抛出误导性的 versionMismatch。
            if !force, previousIsCompatibleRuntimeHit, let previous {
                return PreparationOutcome(profile: previous, usingPreviousAfterFailure: true)
            }
            throw error
        }
    }

    func resourceInventory(profileID: UUID, expectedSourceRevision: UUID) async throws -> ProfileResourceInventory {
        do { return try await inspectResources(profileID: profileID, expectedSourceRevision: expectedSourceRevision) }
        catch { throw CoreResourceInventory.failure(error) }
    }

    private func inspectResources(profileID: UUID, expectedSourceRevision: UUID) async throws -> ProfileResourceInventory {
        let (record, source) = try await input(profileID)
        guard record.revisionID == expectedSourceRevision else { throw ProfileLibraryError.revisionConflict }
        let context = try await localContext(record, source: source)
        let prepared = try await prepared(record, source: source, context: context, target: .appleTunnel)
        let entries = try await CoreResourceInventory.describe(source: source, prepared: prepared)
        try await checkRevision(record)
        try await checkAttachments(context)
        let inventory = ProfileResourceInventory(profileID: profileID, sourceRevisionID: record.revisionID,
            preparedRevisionID: prepared?.snapshot.revisionID, preparedAt: prepared?.preparedAt,
            preparedYAMLDigest: prepared.map { SnapshotReader.digest($0.snapshot.yaml) }, entries: entries)
        try inventory.validate()
        return inventory
    }

    func refreshResources(profileID: UUID, expectedSourceRevision: UUID) async throws -> ProfileResourceInventory {
        do {
            _ = try await prepare(profileID, force: true, expectedSourceRevision: expectedSourceRevision, target: .appleTunnel)
            return try await inspectResources(profileID: profileID, expectedSourceRevision: expectedSourceRevision)
        } catch { throw CoreResourceInventory.failure(error) }
    }

    func readPreparedRules(_ binding: PreparedRuleBinding, query: ResourceRuleQuery) async throws -> FrozenRuleReply {
        do {
            try query.validate()
            return try await ruleReads.perform { try await self.readPreparedRuleSnapshot(binding, query: query) }
        } catch { throw CoreResourceInventory.failure(error) }
    }

    private func readPreparedRuleSnapshot(_ binding: PreparedRuleBinding, query: ResourceRuleQuery) async throws -> FrozenRuleReply {
        do {
            try Task.checkCancellation()
            let (record, source) = try await input(binding.profileID)
            guard record.revisionID == binding.sourceRevisionID else { throw ProfileResourceFailure.sourceChanged }
            let context = try await localContext(record, source: source)
            guard let prepared = try await prepared(record, source: source, context: context, target: .appleTunnel),
                  prepared.snapshot.revisionID == binding.preparedRevisionID else { throw ProfileResourceFailure.preparationChanged }
            let result = try await CoreResourceRules.read(prepared.snapshot.yaml, query: query)
            try await checkRevision(record)
            try await checkAttachments(context)
            guard try await cache.isCurrent(profileID: record.id, sourceRevisionID: record.revisionID, source: source,
                                            snapshotRevisionID: binding.preparedRevisionID, localAttachmentRevisionID: context.state.matchingRevisionID,
                                            target: .appleTunnel) else { throw ProfileResourceFailure.preparationChanged }
            try Task.checkCancellation()
            return result
        } catch { throw CoreResourceInventory.failure(error) }
    }

    func remove(_ id: UUID) async throws {
        generations.removeValue(forKey: id)
        try await cache.remove(profileID: id)
        try await attachments.remove(profileID: id)
    }

    func cleanup() async throws {
        let valid = Set(try await library.records().map(\.id))
        try await cache.prune(validProfileIDs: valid)
        try await attachments.cleanup()
    }

    private struct LocalContext: Sendable {
        let state: LocalResourceAttachmentState
        let requirements: [LocalResourceRequirement]
    }

    func localResourceInventory(profileID: UUID, expectedSourceRevision: UUID) async throws -> LocalResourceInventory {
        do {
            let (record, source) = try await input(profileID)
            guard record.revisionID == expectedSourceRevision else { throw ProfileLibraryError.revisionConflict }
            let context = try await localContext(record, source: source)
            let cached = try await prepared(record, source: source, context: context, target: .appleTunnel)
            try await checkAttachments(context)
            return LocalResourceInventory(state: context.state, requirements: context.requirements,
                preparedRevisionID: cached?.snapshot.revisionID, preparedAt: cached?.preparedAt)
        } catch { throw CoreResourceInventory.failure(error) }
    }

    func saveLocalResource(_ resource: SnapshotResource, binding: LocalResourceAttachmentBinding,
                           replacing expectedRevisionID: UUID?) async throws -> LocalResourceInventory {
        do {
            let previousGeneration = generations[binding.profileID]
            let (record, source) = try await input(binding.profileID)
            guard try LocalResourceAttachmentBinding(profileID: record.id, sourceRevisionID: record.revisionID, source: source) == binding else { throw ProfileLibraryError.revisionConflict }
            let context = try await localContext(record, source: source)
            guard context.state.storedRevisionID == expectedRevisionID else { throw LocalResourceAttachmentError.revisionConflict }
            guard let selected = context.requirements.first(where: { $0.id == resource.filename }) else { throw LocalResourceAttachmentError.invalidContent }
            let replaced = Set(context.requirements.filter { $0.relativePath == selected.relativePath }.map(\.id))
            // 被替换的损坏输入不用重读；其他路径仍逐份验证，且不把整组私有字节交给界面。
            let previous = try await attachments.load(for: binding, excluding: replaced)
            guard previous?.revisionID == context.state.matchingRevisionID else { throw LocalResourceAttachmentError.revisionConflict }
            let merged = try LocalResourceRequirement.replacing(resource, in: previous?.resources ?? [], requirements: context.requirements)
            try await checkRevision(record)
            guard generations[record.id] == previousGeneration else { throw CancellationError() }
            return try await saveLocalResources(merged, binding: binding, replacing: expectedRevisionID)
        } catch { throw CoreResourceInventory.failure(error) }
    }

    // 保存的是待准备的明确字节输入；不下载、热替换会话或宣称资源已经通过内核校验。
    func saveLocalResources(_ resources: [SnapshotResource], binding: LocalResourceAttachmentBinding,
                            replacing expectedRevisionID: UUID?) async throws -> LocalResourceInventory {
        do {
            let previousGeneration = generations[binding.profileID]
            let (record, source) = try await input(binding.profileID)
            let actual = try LocalResourceAttachmentBinding(profileID: record.id, sourceRevisionID: record.revisionID, source: source)
            guard actual == binding else { throw ProfileLibraryError.revisionConflict }
            let context = try await localContext(record, source: source)
            _ = try LocalResourceRequirement.matching(resources, requirements: context.requirements, requireComplete: false)
            guard context.state.storedRevisionID == expectedRevisionID else { throw LocalResourceAttachmentError.revisionConflict }
            guard generations[record.id] == previousGeneration else { throw CancellationError() }
            let ticket = UUID(); generations[record.id] = ticket
            defer { if generations[record.id] == ticket { generations.removeValue(forKey: record.id) } }
            try await requireCurrent(record, ticket: ticket)
            let saved = try await attachments.save(resources, for: binding, replacing: expectedRevisionID)
            try await requireCurrent(record, ticket: ticket)
            let state = try await attachments.inspect(for: binding)
            guard state.matchingRevisionID == saved.revisionID else { throw LocalResourceAttachmentError.revisionConflict }
            return LocalResourceInventory(state: state, requirements: context.requirements)
        } catch { throw CoreResourceInventory.failure(error) }
    }

    func removeLocalResources(binding: LocalResourceAttachmentBinding, expectedRevisionID: UUID) async throws -> LocalResourceInventory {
        do {
            let previousGeneration = generations[binding.profileID]
            let (record, source) = try await input(binding.profileID)
            let actual = try LocalResourceAttachmentBinding(profileID: record.id, sourceRevisionID: record.revisionID, source: source)
            guard actual == binding else { throw ProfileLibraryError.revisionConflict }
            let context = try await localContext(record, source: source)
            guard context.state.matchingRevisionID == expectedRevisionID else { throw LocalResourceAttachmentError.revisionConflict }
            guard generations[record.id] == previousGeneration else { throw CancellationError() }
            let ticket = UUID(); generations[record.id] = ticket
            defer { if generations[record.id] == ticket { generations.removeValue(forKey: record.id) } }
            try await requireCurrent(record, ticket: ticket)
            try await attachments.remove(binding: binding, expectedRevisionID: expectedRevisionID)
            try await requireCurrent(record, ticket: ticket)
            let state = try await attachments.inspect(for: binding)
            guard state.matchingRevisionID == nil else { throw LocalResourceAttachmentError.revisionConflict }
            return LocalResourceInventory(state: state, requirements: context.requirements)
        } catch { throw CoreResourceInventory.failure(error) }
    }

    private func localContext(_ record: ProfileRecord, source: Data) async throws -> LocalContext {
        let binding = try LocalResourceAttachmentBinding(profileID: record.id, sourceRevisionID: record.revisionID, source: source)
        // 仅复用相同版本、相同原文的静态解析结果。每次仍校验本地附件。
        let requirements: [LocalResourceRequirement]
        if let lastRequirements, lastRequirements.binding == binding {
            requirements = lastRequirements.values
        } else {
            requirements = try await preparer.localResourceRequirements(source)
            lastRequirements = (binding, requirements)
        }
        let state = try await attachments.inspect(for: binding)
        try LocalResourceInventory(state: state, requirements: requirements).validate()
        try await checkRevision(record)
        return LocalContext(state: state, requirements: requirements)
    }

    private func prepared(_ record: ProfileRecord, source: Data, context: LocalContext, target: RuntimeTarget) async throws -> PreparedProfile? {
        // 首次缺附件不能拿旧版无附件身份的 file 缓存充当成功。
        guard context.requirements.isEmpty || context.state.matchingRevisionID != nil else { return nil }
        let value = try await cache.load(profileID: record.id, sourceRevisionID: record.revisionID, source: source,
                                         localAttachmentRevisionID: context.state.matchingRevisionID, target: target)
        try await checkRevision(record); try await checkAttachments(context)
        return value
    }

    private func checkAttachments(_ context: LocalContext) async throws {
        guard try await attachments.isCurrent(context.state.binding, revisionID: context.state.matchingRevisionID) else {
            throw ProfileResourceFailure.attachmentChanged
        }
        try Task.checkCancellation()
    }

    private func requireCurrent(_ record: ProfileRecord, ticket: UUID, context: LocalContext) async throws {
        try await requireCurrent(record, ticket: ticket); try await checkAttachments(context)
        guard generations[record.id] == ticket else { throw CancellationError() }
    }

    private func input(_ id: UUID) async throws -> (ProfileRecord, Data) {
        guard let record = try await library.records().first(where: { $0.id == id }) else { throw ProfileLibraryError.notFound }
        let source = try await library.content(for: id)
        try await checkRevision(record)
        return (record, source)
    }

    private func checkRevision(_ record: ProfileRecord) async throws {
        guard try await library.records().first(where: { $0.id == record.id })?.revisionID == record.revisionID else {
            throw ProfileLibraryError.revisionConflict
        }
    }

    private func requireCurrent(_ record: ProfileRecord, ticket: UUID) async throws {
        try Task.checkCancellation()
        guard generations[record.id] == ticket else { throw CancellationError() }
        try await checkRevision(record)
        guard generations[record.id] == ticket else { throw CancellationError() }
    }

    private func buildCatalog(_ yaml: Data, resources: [SnapshotResource]) async -> (OfflineNodeCatalog?, CatalogAvailability) {
        do {
            let encoded = try await preparer.buildNodeCatalog(yaml, resources: resources)
            let catalog = try JSONDecoder().decode(OfflineNodeCatalog.self, from: encoded)
            try catalog.validate()
            return (catalog, .available)
        } catch ResourcePreparationError.limitExceeded {
            return (nil, .exceedsLimit)
        } catch {
            return (nil, .unavailable)
        }
    }
}
