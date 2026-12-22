import Foundation

public enum ConnectionTarget: String, Codable, Sendable {
    case macSystemProxy
    case macTunnel
    case iosTunnel

    public var title: String {
        switch self {
        case .macSystemProxy: return "Mac 系统代理"
        case .macTunnel: return "Mac TUN"
        case .iosTunnel: return "iPhone 隧道"
        }
    }
}

public enum CacheHitReason: String, Codable, Sendable {
    case exactMatch
    case staleAllowed
    case miss
    case missingAttachment
    case corrupted
    case versionMismatch
    case lastKnownGoodFallback

    public var title: String {
        switch self {
        case .exactMatch: return "命中当前运行版本"
        case .staleAllowed: return "命中本地版本（后台待更新）"
        case .miss: return "尚未生成运行版本"
        case .missingAttachment: return "缺少本地附件"
        case .corrupted: return "本地缓存损坏"
        case .versionMismatch: return "配置或内核版本变化"
        case .lastKnownGoodFallback: return "使用上次确认可用版本"
        }
    }
}

public enum AttemptStage: String, Codable, Sendable {
    case resolveVersion
    case preflightConflict
    case authorization
    case coreStart
    case localProxyProbe
    case systemApply
    case readbackVerify
    case extensionLaunch
    case snapshotRead
    case interfaceWait
    case runtimeStage
    case kernelParse
    case kernelStack
    case kernelApply
    case kernelStartStack
    case kernelDNS
    case routingRestore
    case tunnelSettings
    case packetPump
    case sessionConfirm
    case rollback
    case disconnectRestore

    public var title: String {
        switch self {
        case .resolveVersion: return "读取已发布运行版本"
        case .preflightConflict: return "检查网络与代理冲突"
        case .authorization: return "系统授权检查"
        case .coreStart: return "启动本机内核"
        case .localProxyProbe: return "核对本地代理监听"
        case .systemApply: return "写入系统代理"
        case .readbackVerify: return "回读系统生效状态"
        case .extensionLaunch: return "提交隧道扩展启动"
        case .snapshotRead: return "读取运行配置"
        case .interfaceWait: return "选择可用网络接口"
        case .runtimeStage: return "准备数据库文件"
        case .kernelParse: return "解析节点、规则和数据库"
        case .kernelStack: return "创建网络协议栈"
        case .kernelApply: return "应用内核配置"
        case .kernelStartStack: return "启动网络协议栈"
        case .kernelDNS: return "初始化 DNS"
        case .routingRestore: return "恢复节点选择"
        case .tunnelSettings: return "应用系统路由与 DNS"
        case .packetPump: return "启动流量转发"
        case .sessionConfirm: return "确认会话与系统一致"
        case .rollback: return "回滚候选版本"
        case .disconnectRestore: return "恢复原网络设置"
        }
    }
}

public enum FailureRecoveryAction: String, Codable, Sendable {
    case none
    case openLoginItemsSettings
    case openVPNSettings
    case openNetworkSettings
    case retryResources
    case retryRestoreProxy
    case switchNodeOrCheckNetwork
    case retryConnect
    case resolveConflict

    public var buttonTitle: String? {
        switch self {
        case .none: return nil
        case .openLoginItemsSettings: return "打开登录项与扩展"
        case .openVPNSettings: return "打开 VPN 设置"
        case .openNetworkSettings: return "打开网络设置"
        case .retryResources: return "重试准备"
        case .retryRestoreProxy: return "重试恢复代理"
        case .switchNodeOrCheckNetwork: return "切换节点"
        case .retryConnect: return "重试连接"
        case .resolveConflict: return "检查代理设置"
        }
    }
}

public struct StageTiming: Codable, Equatable, Sendable {
    public let stage: AttemptStage
    public let startedAtMonotonicMs: Int64
    public let endedAtMonotonicMs: Int64?
    public let succeeded: Bool?
    public let errorDomain: String?
    public let errorCode: Int?
    public let detailCode: String?

    public init(
        stage: AttemptStage,
        startedAtMonotonicMs: Int64,
        endedAtMonotonicMs: Int64? = nil,
        succeeded: Bool? = nil,
        errorDomain: String? = nil,
        errorCode: Int? = nil,
        detailCode: String? = nil
    ) {
        self.stage = stage
        self.startedAtMonotonicMs = startedAtMonotonicMs
        self.endedAtMonotonicMs = endedAtMonotonicMs
        self.succeeded = succeeded
        self.errorDomain = Self.sanitizeIdentifier(errorDomain, limit: 80)
        self.errorCode = errorCode
        self.detailCode = Self.sanitizeIdentifier(detailCode, limit: 64)
    }

    public var durationMs: Int64? {
        guard let endedAtMonotonicMs, endedAtMonotonicMs >= startedAtMonotonicMs else { return nil }
        return endedAtMonotonicMs - startedAtMonotonicMs
    }

    /// 仅保留字母、数字、点、短横线与下划线，防止原始错误文本混入网址或凭据。
    public static func sanitizeIdentifier(_ value: String?, limit: Int) -> String? {
        guard let value, !value.isEmpty else { return nil }
        let filtered = value.prefix(limit).filter { character in
            character.isASCII && (character.isLetter || character.isNumber || character == "." || character == "_" || character == "-")
        }
        return filtered.isEmpty ? nil : String(filtered)
    }
}

public struct TunnelFailureDetail: Codable, Equatable, Sendable {
    public let kind: String
    public let stage: AttemptStage
    public let errorDomain: String?
    public let errorCode: Int?
    public let detailCode: String?
    public let recoveryAction: FailureRecoveryAction
    public let userMessage: String

    public init(
        kind: String,
        stage: AttemptStage,
        errorDomain: String? = nil,
        errorCode: Int? = nil,
        detailCode: String? = nil,
        recoveryAction: FailureRecoveryAction = .retryConnect,
        userMessage: String
    ) {
        self.kind = StageTiming.sanitizeIdentifier(kind, limit: 64) ?? "unknown"
        self.stage = stage
        self.errorDomain = StageTiming.sanitizeIdentifier(errorDomain, limit: 80)
        self.errorCode = errorCode
        self.detailCode = StageTiming.sanitizeIdentifier(detailCode, limit: 64)
        self.recoveryAction = recoveryAction
        self.userMessage = String(userMessage.prefix(240))
    }
}

public struct ConnectionAttemptContext: Sendable, Equatable {
    public let cacheHitReason: CacheHitReason
    public let authorizationRequired: Bool
    public let resourceCount: Int
    public let resourceBytes: Int
    public let buildVersion: String?
    public let runtimeVersionID: UUID?

    public init(
        cacheHitReason: CacheHitReason = .exactMatch,
        authorizationRequired: Bool = false,
        resourceCount: Int = 0,
        resourceBytes: Int = 0,
        buildVersion: String? = nil,
        runtimeVersionID: UUID? = nil
    ) {
        self.cacheHitReason = cacheHitReason
        self.authorizationRequired = authorizationRequired
        self.resourceCount = max(0, resourceCount)
        self.resourceBytes = max(0, resourceBytes)
        self.buildVersion = StageTiming.sanitizeIdentifier(buildVersion, limit: 32)
        self.runtimeVersionID = runtimeVersionID
    }
}

public struct ConnectionAttemptRecord: Codable, Equatable, Sendable {
    public let attemptID: UUID
    public let sessionID: UUID?
    public let runtimeVersionID: UUID?
    public let buildVersion: String?
    public let target: ConnectionTarget
    public let cacheHitReason: CacheHitReason
    public let authorizationRequired: Bool
    public let resourceCount: Int
    public let resourceBytes: Int
    public let stages: [StageTiming]
    public let lastConfirmedStage: AttemptStage?
    public let firstFailure: TunnelFailureDetail?
    public let cleanupResult: String?
    public let startedAtMilliseconds: Int64
    public let finishedAtMilliseconds: Int64?

    public init(
        attemptID: UUID,
        sessionID: UUID? = nil,
        runtimeVersionID: UUID? = nil,
        buildVersion: String? = nil,
        target: ConnectionTarget,
        cacheHitReason: CacheHitReason,
        authorizationRequired: Bool,
        resourceCount: Int,
        resourceBytes: Int,
        stages: [StageTiming],
        lastConfirmedStage: AttemptStage?,
        firstFailure: TunnelFailureDetail?,
        cleanupResult: String? = nil,
        startedAtMilliseconds: Int64,
        finishedAtMilliseconds: Int64? = nil
    ) {
        self.attemptID = attemptID
        self.sessionID = sessionID
        self.runtimeVersionID = runtimeVersionID
        self.buildVersion = StageTiming.sanitizeIdentifier(buildVersion, limit: 32)
        self.target = target
        self.cacheHitReason = cacheHitReason
        self.authorizationRequired = authorizationRequired
        self.resourceCount = max(0, resourceCount)
        self.resourceBytes = max(0, resourceBytes)
        self.stages = stages
        self.lastConfirmedStage = lastConfirmedStage
        self.firstFailure = firstFailure
        self.cleanupResult = StageTiming.sanitizeIdentifier(cleanupResult, limit: 64)
        self.startedAtMilliseconds = startedAtMilliseconds
        self.finishedAtMilliseconds = finishedAtMilliseconds
    }

    /// 供用户一键复制的脱敏诊断文本，仅包含枚举标识、耗时与数字错误码。
    public func sanitizedSummaryText() -> String {
        var lines: [String] = []
        lines.append("Velune 脱敏连接诊断")
        lines.append("尝试 ID: \(attemptID.uuidString)")
        if let buildVersion { lines.append("构建版本: \(buildVersion)") }
        lines.append("目标: \(target.rawValue)")
        lines.append("缓存: \(cacheHitReason.rawValue)")
        lines.append("需授权: \(authorizationRequired ? "yes" : "no")")
        lines.append("资源: \(resourceCount) 项 / \(resourceBytes) 字节")
        if let sessionID { lines.append("会话 ID: \(sessionID.uuidString)") }
        if let runtimeVersionID { lines.append("运行版本 ID: \(runtimeVersionID.uuidString)") }
        if let lastConfirmedStage { lines.append("最后确认阶段: \(lastConfirmedStage.rawValue)") }
        if let firstFailure {
            var parts = ["kind=\(firstFailure.kind)", "stage=\(firstFailure.stage.rawValue)"]
            if let domain = firstFailure.errorDomain { parts.append("domain=\(domain)") }
            if let code = firstFailure.errorCode { parts.append("code=\(code)") }
            if let detail = firstFailure.detailCode { parts.append("detail=\(detail)") }
            lines.append("首个失败: " + parts.joined(separator: ", "))
        }
        if let cleanupResult { lines.append("收尾结果: \(cleanupResult)") }
        if !stages.isEmpty {
            lines.append("阶段耗时:")
            for item in stages {
                let elapsed = item.durationMs.map { "\($0)ms" } ?? "pending"
                let status = item.succeeded.map { $0 ? "ok" : "fail" } ?? "running"
                var suffix = ""
                if let detail = item.detailCode { suffix += " detail=\(detail)" }
                if let domain = item.errorDomain, let code = item.errorCode { suffix += " err=\(domain):\(code)" }
                lines.append("  - \(item.stage.rawValue): \(status) (\(elapsed))\(suffix)")
            }
        }
        return lines.joined(separator: "\n")
    }
}
