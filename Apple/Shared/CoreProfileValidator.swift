import Foundation

actor CoreProfileValidator: ProfileValidating, BackupProfileValidating {
    private let preparer: CoreConfigurationPreparer

    init(
        directory: URL,
        fetcher: any ResourceFetching = SubscriptionDownloader(),
        executor: any CoreOperationExecuting = InProcessCoreExecutor(),
        geoBaseline: any GeoBaselineProviding = GeoBaselineStore()
    ) throws {
        preparer = try CoreConfigurationPreparer(directory: directory, fetcher: fetcher, executor: executor, geoBaseline: geoBaseline)
    }

    func validateForBackupRestore(_ content: Data) async throws -> BackupValidationResult {
        try await preparer.validateForOfflineRestore(content)
    }

    func validate(_ content: Data) async throws {
        let settings = CoreSettingsStore.load()
        let compiled = try await preparer.prepare(content, target: .appleTunnel, coreSettings: settings)
        await ImportPreparation.current?.record(
            source: content,
            target: .appleTunnel,
            coreSettingsDigest: settings.digest,
            compiled: compiled
        )
    }
}

enum CoreProfileValidationError: Error, LocalizedError {
    case invalidConfiguration, resourcesRequired, busy

    var errorDescription: String? {
        switch self {
        case .invalidConfiguration: return "配置无法通过内核检查，请检查 YAML、节点和规则引用。"
        case .resourcesRequired: return "这份配置需要 provider 资源，请先完成资源准备。"
        case .busy: return "内核正在处理其他操作，请稍后重试。"
        }
    }
}

// 校验发生在资料库提交之前。仅在同一次导入任务内交接，避免订阅资源重复下载或被其他配置复用。
actor ImportPreparation {
    struct Entry: Sendable {
        let source: Data
        let target: RuntimeTarget
        let coreSettingsDigest: String
        let compiled: PreparedConfiguration
    }

    @TaskLocal static var current: ImportPreparation?
    private var entry: Entry?

    var hasResult: Bool { entry != nil }

    func record(source: Data, target: RuntimeTarget, coreSettingsDigest: String, compiled: PreparedConfiguration) {
        entry = Entry(source: source, target: target, coreSettingsDigest: coreSettingsDigest, compiled: compiled)
    }

    func take(matching source: Data) -> Entry? {
        guard let entry, source == entry.source else { return nil }
        self.entry = nil
        return entry
    }
}
