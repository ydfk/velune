import Foundation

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

actor CoreProfileValidator: ProfileValidating, BackupProfileValidating {
    private let preparer: CoreConfigurationPreparer

    init(directory: URL, fetcher: any ResourceFetching = SubscriptionDownloader()) throws {
        preparer = try CoreConfigurationPreparer(directory: directory, fetcher: fetcher)
    }

    func validateForBackupRestore(_ content: Data) async throws -> BackupValidationResult {
        try await preparer.validateForOfflineRestore(content)
    }
    func validate(_ content: Data) async throws {
        _ = try await preparer.prepare(content)
    }
}
