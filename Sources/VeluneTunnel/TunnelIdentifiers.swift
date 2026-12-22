import Foundation

public enum TunnelIdentifiers {
    public static let providerBundleID = "dev.velune.tunnel"
    public static let appGroup = "group.dev.velune.shared"
}

// 仅保留本次启动的固定阶段、随机标识与脱敏数值元数据；扩展被系统终止时宿主仍能定位最后一步。
struct TunnelStartupTrace: Codable, Equatable, Sendable {
    enum Stage: String, Codable, Sendable {
        case snapshot, interface, runtime, parsing, stack, applying, startingStack, dns, routing, settings, pump, ready
        case resourceFailed, parseFailed, runtimeBusy, stackFailed, dnsFailed, settingsFailed

        var title: String {
            switch self {
            case .snapshot: "读取运行配置"
            case .interface: "选择 Wi-Fi 或蜂窝网络"
            case .runtime: "准备数据库文件"
            case .parsing: "解析节点、规则和数据库"
            case .stack: "创建网络协议栈"
            case .applying: "应用内核配置"
            case .startingStack: "启动网络协议栈"
            case .resourceFailed: "数据库暂存或校验失败，请更新配置资源"
            case .parseFailed: "内核拒绝运行配置，请检查节点、规则与数据库"
            case .runtimeBusy: "上一次会话仍在退出，请稍后重试"
            case .stackFailed: "网络协议栈初始化失败"
            case .dnsFailed: "DNS 未能初始化"
            case .settingsFailed: "系统未能应用路由与 DNS"
            case .dns: "初始化 DNS"
            case .routing: "恢复节点选择"
            case .settings: "应用系统路由"
            case .pump: "启动流量转发"
            case .ready: "确认隧道会话"
            }
        }

        var attemptStage: AttemptStage {
            switch self {
            case .snapshot: .snapshotRead
            case .interface: .interfaceWait
            case .runtime, .resourceFailed: .runtimeStage
            case .parsing, .parseFailed, .runtimeBusy: .kernelParse
            case .stack, .stackFailed: .kernelStack
            case .applying: .kernelApply
            case .startingStack: .kernelStartStack
            case .dns, .dnsFailed: .kernelDNS
            case .routing: .routingRestore
            case .settings, .settingsFailed: .tunnelSettings
            case .pump: .packetPump
            case .ready: .sessionConfirm
            }
        }
    }

    static let maximumBytes = 16384

    let revision: UUID
    let stage: Stage
    let attemptID: UUID?
    let interfaceType: String?
    let resourceCount: Int?
    let resourceBytes: Int?
    let errorDomain: String?
    let errorCode: Int?
    let stages: [StageTiming]?

    init(
        revision: UUID,
        stage: Stage,
        attemptID: UUID? = nil,
        interfaceType: String? = nil,
        resourceCount: Int? = nil,
        resourceBytes: Int? = nil,
        errorDomain: String? = nil,
        errorCode: Int? = nil,
        stages: [StageTiming]? = nil
    ) {
        self.revision = revision
        self.stage = stage
        self.attemptID = attemptID
        self.interfaceType = StageTiming.sanitizeIdentifier(interfaceType, limit: 32)
        self.resourceCount = resourceCount
        self.resourceBytes = resourceBytes
        self.errorDomain = StageTiming.sanitizeIdentifier(errorDomain, limit: 80)
        self.errorCode = errorCode
        self.stages = stages
    }

    private static func location(_ container: URL) -> URL {
        container.appendingPathComponent("tunnel-start.json")
    }

    func write(in container: URL) {
        // 诊断写入失败时仍须允许系统启动隧道。
        guard let encoded = try? JSONEncoder().encode(self), encoded.count <= Self.maximumBytes else { return }
        try? encoded.write(to: Self.location(container), options: .atomic)
    }

    static func read(in container: URL, revision: UUID, attemptID: UUID? = nil) -> TunnelStartupTrace? {
        guard let bytes = try? Data(contentsOf: location(container)), bytes.count <= maximumBytes,
              let trace = try? JSONDecoder().decode(Self.self, from: bytes),
              trace.revision == revision else { return nil }
        if let attemptID, let traceAttempt = trace.attemptID, traceAttempt != attemptID {
            return nil
        }
        return trace
    }

    static func lastStage(in container: URL, revision: UUID) -> Stage? {
        read(in: container, revision: revision)?.stage
    }
}
