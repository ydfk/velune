#if DEBUG && targetEnvironment(simulator)
import Foundation

// 仅隔离资源测试启用：制造实际缓存替换，或在真实读取前提供可取消的等待窗口。
actor ResourceMemberUITestProvider: ProfileResourceProviding, PreparedRuleProviding {
    private let service: PreparedConfigurationService
    private var reads = 0
    init(service: PreparedConfigurationService) { self.service = service }
    func resourceInventory(profileID: UUID, expectedSourceRevision: UUID) async throws -> ProfileResourceInventory {
        try await service.resourceInventory(profileID: profileID, expectedSourceRevision: expectedSourceRevision)
    }
    func refreshResources(profileID: UUID, expectedSourceRevision: UUID) async throws -> ProfileResourceInventory {
        try await service.refreshResources(profileID: profileID, expectedSourceRevision: expectedSourceRevision)
    }
    func readPreparedRules(_ binding: PreparedRuleBinding, query: ResourceRuleQuery) async throws -> FrozenRuleReply {
        reads += 1
        if reads == 1, ProcessInfo.processInfo.environment["VELUNE_UI_TEST_MEMBER_DELAY"] == "1" { try await Task.sleep(for: .seconds(5)) }
        if reads == 2, ProcessInfo.processInfo.environment["VELUNE_UI_TEST_MEMBER_REPLACE"] == "1" {
            _ = try await service.prepareProfile(binding.profileID, force: true)
        }
        return try await service.readPreparedRules(binding, query: query)
    }
}
#endif
