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
        let compiled = try await preparer.prepare(content)
        await ImportPreparation.current?.record(source: content, compiled: compiled)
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
    @TaskLocal static var current: ImportPreparation?
    private var result: (Data, PreparedConfiguration)?

    var hasResult: Bool { result != nil }

    func record(source: Data, compiled: PreparedConfiguration) { result = (source, compiled) }

    func take(matching source: Data) -> PreparedConfiguration? {
        guard let result, source == result.0 else { return nil }
        self.result = nil
        return result.1
    }
}
