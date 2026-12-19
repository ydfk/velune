import Foundation

// 长时间下载前记录代次，旧请求不能在较新的准备完成后发布缓存。
actor PreparedConfigurationService: ProfilePreparationProviding, ProfileResourceProviding, PreparedRuleProviding, LocalResourceProviding {
    private let library: ProfileLibrary
    private let preparer: CoreConfigurationPreparer
    private let ruleReads = PreparedRuleReadQueue()
    private let attachments: LocalResourceAttachmentStore
    private let cache: PreparedProfileCache
    private let directory: URL
    private var generations: [UUID: UUID] = [:]
    private let now: @Sendable () -> Date

    init(library: ProfileLibrary, directory: URL, fetcher: any ResourceFetching = SubscriptionDownloader(), now: @escaping @Sendable () -> Date = { Date() }) throws {
        self.library = library; self.directory = directory; self.now = now
        preparer = try CoreConfigurationPreparer(directory: directory.appendingPathComponent("work"), fetcher: fetcher)
        cache = PreparedProfileCache(root: directory.appendingPathComponent("cache"))
        attachments = LocalResourceAttachmentStore(root: directory.appendingPathComponent("attachments"))
    }

    func cachedProfile(_ profileID: UUID) async throws -> PreparedProfile? {
        let (record, source) = try await input(profileID)
        let context = try await localContext(record, source: source)
        return try await prepared(record, source: source, context: context)
    }

    func prepareProfile(_ profileID: UUID, force: Bool = false) async throws -> PreparationOutcome {
        try await prepare(profileID, force: force, expectedSourceRevision: nil)
    }

    private func prepare(_ profileID: UUID, force: Bool, expectedSourceRevision: UUID?) async throws -> PreparationOutcome {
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
        do { previous = try await prepared(record, source: source, context: context) }
        catch { previous = nil }
        if !force, let previous {
            let age = now().timeIntervalSince(previous.preparedAt)
            if age >= 0 && age <= 3600 {
                try await requireCurrent(record, ticket: ticket, context: context)
                return PreparationOutcome(profile: previous)
            }
        }
        do {
            let stored = try await attachments.load(for: context.state.binding)
            guard stored?.revisionID == context.state.matchingRevisionID else { throw ProfileResourceFailure.attachmentChanged }
            let files = try LocalResourceRequirement.matching(stored?.resources ?? [], requirements: context.requirements, requireComplete: true)
            let compiled: PreparedConfiguration
            if !force, files.isEmpty, let verified = await ImportPreparation.current?.take(matching: source) {
                compiled = verified
            } else {
                compiled = try await preparer.prepare(source, localResources: files)
            }
            try await requireCurrent(record, ticket: ticket, context: context)
            let catalogResult = await buildCatalog(compiled.yaml, resources: compiled.resources)
            try await requireCurrent(record, ticket: ticket, context: context)
            let saved = try await cache.save(profileID: profileID, sourceRevisionID: record.revisionID,
                                            source: source, yaml: compiled.yaml, resources: compiled.resources,
                                            catalog: catalogResult.0, catalogAvailability: catalogResult.1, preparedAt: now(),
                                            localAttachmentRevisionID: context.state.matchingRevisionID,
                                            validatePublication: { try await self.requireCurrent(record, ticket: ticket, context: context) })
            try await requireCurrent(record, ticket: ticket, context: context)
            return PreparationOutcome(profile: saved)
        } catch is CancellationError { throw CancellationError() }
        catch {
            try await requireCurrent(record, ticket: ticket, context: context)
            if !force, let previous { return PreparationOutcome(profile: previous, usingPreviousAfterFailure: true) }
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
        let prepared = try await prepared(record, source: source, context: context)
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
            _ = try await prepare(profileID, force: true, expectedSourceRevision: expectedSourceRevision)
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
            guard let prepared = try await prepared(record, source: source, context: context),
                  prepared.snapshot.revisionID == binding.preparedRevisionID else { throw ProfileResourceFailure.preparationChanged }
            let result = try await CoreResourceRules.read(prepared.snapshot.yaml, query: query)
            try await checkRevision(record)
            try await checkAttachments(context)
            guard try await cache.isCurrent(profileID: record.id, sourceRevisionID: record.revisionID, source: source,
                                           snapshotRevisionID: binding.preparedRevisionID, localAttachmentRevisionID: context.state.matchingRevisionID) else { throw ProfileResourceFailure.preparationChanged }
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
            let cached = try await prepared(record, source: source, context: context)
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
        let requirements = try await preparer.localResourceRequirements(source)
        let state = try await attachments.inspect(for: binding)
        try LocalResourceInventory(state: state, requirements: requirements).validate()
        try await checkRevision(record)
        return LocalContext(state: state, requirements: requirements)
    }

    private func prepared(_ record: ProfileRecord, source: Data, context: LocalContext) async throws -> PreparedProfile? {
        // 首次缺附件不能拿旧版无附件身份的 file 缓存充当成功。
        guard context.requirements.isEmpty || context.state.matchingRevisionID != nil else { return nil }
        let value = try await cache.load(profileID: record.id, sourceRevisionID: record.revisionID, source: source,
                                        localAttachmentRevisionID: context.state.matchingRevisionID)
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
        let workspace = directory.appendingPathComponent("catalog-" + UUID().uuidString)
        do {
            try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            defer { try? FileManager.default.removeItem(at: workspace) }
            try RuntimeResourceStager.stage(resources, in: workspace)
            let encoded: (Int32, Data) = await Task.detached {
                var output = Data(repeating: 0, count: OfflineNodeCatalog.maximumBytes)
                let capacity = Int32(output.count)
                let status = output.withUnsafeMutableBytes { target in
                    yaml.withUnsafeBytes { source in
                        workspace.path.withCString {
                            VeluneBuildNodeCatalog(source.baseAddress!.assumingMemoryBound(to: CChar.self), Int32(source.count),
                                                   $0, target.baseAddress!.assumingMemoryBound(to: CChar.self), capacity)
                        }
                    }
                }
                return (status, status > 0 ? Data(output.prefix(Int(status))) : Data())
            }.value
            if encoded.0 == -7 { return (nil, .exceedsLimit) }
            guard encoded.0 > 0 else { return (nil, .unavailable) }
            let catalog = try JSONDecoder().decode(OfflineNodeCatalog.self, from: encoded.1)
            try catalog.validate()
            return (catalog, .available)
        } catch { return (nil, .unavailable) }
    }
}
