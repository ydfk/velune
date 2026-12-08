#if DEBUG && targetEnvironment(simulator)
import Foundation

// 仅用于隔离的模拟器界面测试；运行本地核心控制，不建立或冒充系统 VPN。
@MainActor final class NodeUITestDriver: CoreControlling {
    private var runtime: DeviceRoutingRuntime?
    private let preferences: URL
    private let profileID: UUID
    private let directory = FileManager.default.temporaryDirectory.appendingPathComponent("velune-node-ui-" + UUID().uuidString)
    private(set) var report: ProviderReport

    init(rootID: UUID) {
        profileID = rootID
        preferences = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Velune/UITests").appendingPathComponent(rootID.uuidString).appendingPathComponent("node-test")
        report = ProviderReport(phase: .stopped)
    }

    func start() async throws {
        let directory = directory, preferences = preferences, profileID = profileID
        runtime = try await Task.detached {
            let yaml = Data("""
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
            let core = try PacketRuntime(configuration: yaml, directory: directory, outboundInterface: "")
            return DeviceRoutingRuntime(core: core, store: DeviceRoutingStore(container: preferences), profileID: profileID)
        }.value
        report = ProviderReport(phase: .running, sessionID: UUID(),
                                identity: TunnelIdentity(profileID: profileID, revisionID: UUID()),
                                restoration: runtime?.restoration)
    }

    func control(_ request: CoreControlRequest, session: ProviderReport) async throws -> CoreControlReply {
        guard session == report, let runtime else { throw CoreControlFailure.notRunning }
        // 延迟与网络端点由 Go 回环集成测试验证；界面测试不访问公共测试地址。
        guard request.command != .delay else { throw CoreControlFailure.testFailed }
        return try await Task.detached { try runtime.control(request) }.value
    }

    deinit { runtime?.stop(); try? FileManager.default.removeItem(at: directory) }
}
#endif
