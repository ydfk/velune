import Foundation

// 长时间下载前记录代次，旧请求不能在较新的准备完成后发布缓存。
actor PreparedConfigurationService: ProfilePreparationProviding, ProfileResourceProviding, PreparedRuleProviding {
    private let library: ProfileLibrary
    private let preparer: CoreConfigurationPreparer
    private let ruleReads = PreparedRuleReadQueue()
    private let cache: PreparedProfileCache
    private let directory: URL
    private var generations: [UUID: UUID] = [:]
    private let now: @Sendable () -> Date

    init(library: ProfileLibrary, directory: URL, fetcher: any ResourceFetching = SubscriptionDownloader(), now: @escaping @Sendable () -> Date = { Date() }) throws {
        self.library = library; self.directory = directory; self.now = now
        preparer = try CoreConfigurationPreparer(directory: directory.appendingPathComponent("work"), fetcher: fetcher)
        cache = PreparedProfileCache(root: directory.appendingPathComponent("cache"))
    }

    func cachedProfile(_ profileID: UUID) async throws -> PreparedProfile? {
        let (record, source) = try await input(profileID)
        let loaded = try await cache.load(profileID: profileID, sourceRevisionID: record.revisionID, source: source)
        try await checkRevision(record)
        return loaded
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
        let previous: PreparedProfile?
        do { previous = try await cache.load(profileID: profileID, sourceRevisionID: record.revisionID, source: source) }
        catch { previous = nil }
        if !force, let previous {
            let age = now().timeIntervalSince(previous.preparedAt)
            if age >= 0 && age <= 3600 {
                try await requireCurrent(record, ticket: ticket)
                return PreparationOutcome(profile: previous)
            }
        }
        do {
            let compiled = try await preparer.prepare(source)
            try await requireCurrent(record, ticket: ticket)
            let catalogResult = await buildCatalog(compiled.yaml)
            try await requireCurrent(record, ticket: ticket)
            let saved = try await cache.save(profileID: profileID, sourceRevisionID: record.revisionID,
                                            source: source, yaml: compiled.yaml, resources: compiled.resources,
                                            catalog: catalogResult.0, catalogAvailability: catalogResult.1, preparedAt: now())
            try await requireCurrent(record, ticket: ticket)
            return PreparationOutcome(profile: saved)
        } catch is CancellationError { throw CancellationError() }
        catch {
            try await requireCurrent(record, ticket: ticket)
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
        let prepared = try await cache.load(profileID: profileID, sourceRevisionID: record.revisionID, source: source)
        let entries = try await CoreResourceInventory.describe(source: source, prepared: prepared)
        try await checkRevision(record)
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
            guard let prepared = try await cache.load(profileID: record.id, sourceRevisionID: record.revisionID, source: source),
                  prepared.snapshot.revisionID == binding.preparedRevisionID else { throw ProfileResourceFailure.preparationChanged }
            let result = try await CoreResourceRules.read(prepared.snapshot.yaml, query: query)
            try await checkRevision(record)
            guard try await cache.isCurrent(profileID: record.id, sourceRevisionID: record.revisionID, source: source,
                                           snapshotRevisionID: binding.preparedRevisionID) else { throw ProfileResourceFailure.preparationChanged }
            try Task.checkCancellation()
            return result
        } catch { throw CoreResourceInventory.failure(error) }
    }

    func remove(_ id: UUID) async throws {
        generations.removeValue(forKey: id)
        try await cache.remove(profileID: id)
    }

    func cleanup() async throws {
        let valid = Set(try await library.records().map(\.id))
        try await cache.prune(validProfileIDs: valid)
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

    private func buildCatalog(_ yaml: Data) async -> (OfflineNodeCatalog?, CatalogAvailability) {
        let workspace = directory.appendingPathComponent("catalog-" + UUID().uuidString)
        do {
            try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            defer { try? FileManager.default.removeItem(at: workspace) }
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
