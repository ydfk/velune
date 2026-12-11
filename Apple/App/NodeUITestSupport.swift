#if DEBUG && targetEnvironment(simulator)
import Foundation

// 仅用于隔离的模拟器界面测试；运行本地核心控制，不建立或冒充系统 VPN。
@MainActor final class NodeUITestDriver: CoreControlling {
    private var runtime: DeviceRoutingRuntime?
    private let connections: SyntheticConnections?
    private let logs: SyntheticLogs?
    private var logReads = 0
    private let preferences: URL
    private let directory = FileManager.default.temporaryDirectory.appendingPathComponent("velune-node-ui-" + UUID().uuidString)
    private(set) var report = ProviderReport(phase: .stopped)

    private static let baseConfiguration = Data("""
    mode: rule
    proxies:
      - {name: A, type: direct}
      - {name: B, type: direct}
    proxy-groups:
      - name: Choice
        type: select
        proxies: [A, B, REJECT]
        url: http://127.0.0.1:9
    rules: ["MATCH,Choice"]
    dns:
      enable: true
      enhanced-mode: redir-host
      nameserver: [127.0.0.1]
    """.utf8)

    static var configuration: Data {
        let environment = ProcessInfo.processInfo.environment
        if environment["VELUNE_UI_TEST_RULES"] == "1", UUID(uuidString: environment["VELUNE_UI_TEST_ROOT"] ?? "") != nil {
            return RuleUITestConfiguration.make(base: baseConfiguration)
        }
        return baseConfiguration
    }

    init(rootID: UUID) {
        logs = ProcessInfo.processInfo.environment["VELUNE_UI_TEST_LOG_FIXTURE"] == "1" ? SyntheticLogs() : nil
        connections = ProcessInfo.processInfo.environment["VELUNE_UI_TEST_CONNECTIONS"] == "1" ? SyntheticConnections() : nil
        preferences = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Velune/UITests").appendingPathComponent(rootID.uuidString).appendingPathComponent("node-test")
    }

    func start(profileID: UUID, configuration: Data? = nil, storeContainer: URL? = nil,
               preparation: RoutingPreparationIdentity? = nil) async throws {
        let directory = directory, preferences = storeContainer ?? preferences, yaml = configuration ?? Self.configuration
        runtime = try await Task.detached {
            let core = try PacketRuntime(configuration: yaml, directory: directory, outboundInterface: "")
            return DeviceRoutingRuntime(core: core, store: DeviceRoutingStore(container: preferences), profileID: profileID, preparation: preparation)
        }.value
        report = ProviderReport(phase: .running, sessionID: UUID(),
                                identity: TunnelIdentity(profileID: profileID, revisionID: UUID()),
                                restoration: runtime?.restoration)
    }

    func control(_ request: CoreControlRequest, session: ProviderReport) async throws -> CoreControlReply {
        guard session == report, let runtime else { throw CoreControlFailure.notRunning }
        if [.ruleScopes, .rules, .ruleText].contains(request.command), ProcessInfo.processInfo.environment["VELUNE_UI_TEST_RULE_FAILURE"] == "1" {
            return CoreControlReply(error: .operationFailed)
        }
        if request.command == .logs {
            logReads += 1
            let environment = ProcessInfo.processInfo.environment
            if environment["VELUNE_UI_TEST_LOG_FAILURE"] == "1" ||
                (environment["VELUNE_UI_TEST_LOG_FAILURE_AFTER_FIRST_READ"] == "1" && logReads > 1) {
                return CoreControlReply(error: .operationFailed)
            }
        }
        if let reply = logs?.reply(request) { return reply }
        if let reply = connections?.reply(request) { return reply }
        // 延迟与网络端点由 Go 回环集成测试验证；界面测试不访问公共测试地址。
        guard request.command != .delay else { throw CoreControlFailure.testFailed }
        return try await Task.detached { try runtime.control(request) }.value
    }

    deinit { runtime?.stop(); try? FileManager.default.removeItem(at: directory) }
}
#endif
