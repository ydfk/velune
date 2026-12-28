import CryptoKit
import Foundation

/// 运行配置的目标平台与接入方式。
public enum RuntimeTarget: String, Codable, Sendable, CaseIterable {
    case appleTunnel = "apple-tunnel"
    case macLocalProxy = "mac-local-proxy"

    public var title: String {
        switch self {
        case .appleTunnel: return "系统隧道 (TUN)"
        case .macLocalProxy: return "Mac 系统代理"
        }
    }
}

public struct AliasConversion: Codable, Equatable, Sendable {
    public let from: String
    public let to: String
    public let scope: String
    public let count: Int

    public init(from: String, to: String, scope: String, count: Int) {
        self.from = from
        self.to = to
        self.scope = scope
        self.count = max(0, count)
    }
}

public struct SkippedRuleSummary: Codable, Equatable, Sendable {
    public let scope: String
    public let ruleType: String
    public let count: Int
    public let consequence: String

    public init(scope: String, ruleType: String, count: Int, consequence: String) {
        self.scope = scope
        self.ruleType = ruleType
        self.count = max(0, count)
        self.consequence = consequence
    }
}

/// 脱敏后的双目标配置适配摘要，不包含节点地址、凭据、订阅链接或规则内容。
public struct AdaptationReport: Codable, Equatable, Sendable {
    // 必须与 CoreBridge/resource_compile.go 中的 CurrentAdapterVer / CurrentCoreVer 严格保持一致（由单元测试校验）。
    public static let currentAdapterVersion = 6
    public static let currentCoreVersion = "1.19.34"

    public let schemaVersion: Int
    public let target: RuntimeTarget
    public let adapterVersion: Int
    public let coreVersion: String
    public let disabledInbounds: Bool
    public let disabledExternalController: Bool
    public let disabledAllowLan: Bool
    public let dnsStrategy: String
    public let convertedAliases: [AliasConversion]
    public let skippedRules: [SkippedRuleSummary]
    public let sourceBytes: Int
    public let compiledBytes: Int
    public let resourceCount: Int
    public let resourceTotalBytes: Int

    public init(
        schemaVersion: Int = 1,
        target: RuntimeTarget,
        adapterVersion: Int = AdaptationReport.currentAdapterVersion,
        coreVersion: String = AdaptationReport.currentCoreVersion,
        disabledInbounds: Bool = false,
        disabledExternalController: Bool = false,
        disabledAllowLan: Bool = false,
        dnsStrategy: String = "default",
        convertedAliases: [AliasConversion] = [],
        skippedRules: [SkippedRuleSummary] = [],
        sourceBytes: Int = 0,
        compiledBytes: Int = 0,
        resourceCount: Int = 0,
        resourceTotalBytes: Int = 0
    ) {
        self.schemaVersion = schemaVersion
        self.target = target
        self.adapterVersion = adapterVersion
        self.coreVersion = coreVersion
        self.disabledInbounds = disabledInbounds
        self.disabledExternalController = disabledExternalController
        self.disabledAllowLan = disabledAllowLan
        self.dnsStrategy = dnsStrategy
        self.convertedAliases = convertedAliases
        self.skippedRules = skippedRules
        self.sourceBytes = max(0, sourceBytes)
        self.compiledBytes = max(0, compiledBytes)
        self.resourceCount = max(0, resourceCount)
        self.resourceTotalBytes = max(0, resourceTotalBytes)
    }

    public var totalSkippedCount: Int {
        skippedRules.reduce(0) { $0 + $1.count }
    }

    public var compatibilityNotice: String? {
        let skipped = totalSkippedCount
        let converted = convertedAliases.reduce(0) { $0 + $1.count }
        var parts: [String] = []
        if skipped > 0 {
            parts.append("已跳过 \(skipped) 条不支持的规则（如 URL-REGEX），相关请求将匹配后续规则，原文已保留。")
        }
        if converted > 0 {
            parts.append("已将 \(converted) 条 DEST-PORT 转为 DST-PORT。")
        }
        return parts.isEmpty ? nil : parts.joined()
    }
}

/// 由全部输入维度决定的确定性运行版本标识，避免相同内容每次连接生成随机 UUID 重复落盘。
public enum RuntimeVersionKey {
    public static func snapshotID(
        profileID: UUID,
        sourceRevisionID: UUID,
        sourceDigest: String,
        localAttachmentRevisionID: UUID?,
        target: RuntimeTarget,
        adapterVersion: Int = AdaptationReport.currentAdapterVersion,
        coreVersion: String = AdaptationReport.currentCoreVersion,
        coreSettingsDigest: String = CoreSettings.default.digest,
        compiledYAMLDigest: String,
        resourceManifestDigest: String
    ) -> UUID {
        let components: [String] = [
            "velune-runtime-v1",
            profileID.uuidString,
            sourceRevisionID.uuidString,
            sourceDigest,
            localAttachmentRevisionID?.uuidString ?? "none",
            target.rawValue,
            String(adapterVersion),
            coreVersion,
            coreSettingsDigest,
            compiledYAMLDigest,
            resourceManifestDigest
        ]
        let hash = Array(SHA256.hash(data: Data(components.joined(separator: "\0").utf8)))
        var bytes: uuid_t = (
            hash[0], hash[1], hash[2], hash[3],
            hash[4], hash[5], hash[6], hash[7],
            hash[8], hash[9], hash[10], hash[11],
            hash[12], hash[13], hash[14], hash[15]
        )
        // 标记 RFC 4122 版本 5 与变体位，保持 UUID 规范且完全确定。
        bytes.6 = (bytes.6 & 0x0F) | 0x50
        bytes.8 = (bytes.8 & 0x3F) | 0x80
        return UUID(uuid: bytes)
    }

    public static func resourceManifestDigest(for resources: [SnapshotResource]) -> String {
        let entries = resources
            .sorted { $0.filename < $1.filename }
            .map { "\($0.filename):\($0.content.count):\(SnapshotReader.digest($0.content))" }
        return SnapshotReader.digest(Data(entries.joined(separator: "\n").utf8))
    }

    public static func resourceManifestDigest(for locations: [SnapshotResourceLocation]) -> String {
        let entries = locations
            .sorted { $0.filename < $1.filename }
            .map { "\($0.filename):\($0.byteCount):\($0.digest)" }
        return SnapshotReader.digest(Data(entries.joined(separator: "\n").utf8))
    }
}

public enum ProfileReadinessState: String, Codable, Sendable {
    case ready
    case readyStale
    case missing
    case missingAttachment
    case versionMismatch
    case corrupted
}

public struct ProfileReadiness: Sendable, Equatable {
    public let profileID: UUID
    public let target: RuntimeTarget
    public let state: ProfileReadinessState
    public let snapshotRevisionID: UUID?
    public let preparedAt: Date?
    public let resourceCount: Int
    public let resourceBytes: Int
    public let report: AdaptationReport?

    public var isConnectable: Bool {
        state == .ready || state == .readyStale
    }

    public init(
        profileID: UUID,
        target: RuntimeTarget,
        state: ProfileReadinessState,
        snapshotRevisionID: UUID? = nil,
        preparedAt: Date? = nil,
        resourceCount: Int = 0,
        resourceBytes: Int = 0,
        report: AdaptationReport? = nil
    ) {
        self.profileID = profileID
        self.target = target
        self.state = state
        self.snapshotRevisionID = snapshotRevisionID
        self.preparedAt = preparedAt
        self.resourceCount = resourceCount
        self.resourceBytes = resourceBytes
        self.report = report
    }
}

/// 启动最小集合，仅含已校验运行 YAML、必要 Geo 资源文件位置与适配摘要，不含离线目录或全量外部资源字节。
public struct ReadyRuntimeBuild: Sendable {
    public let profileID: UUID
    public let sourceRevisionID: UUID
    public let target: RuntimeTarget
    public let snapshotRevisionID: UUID
    public let yaml: Data
    public let geoResourceLocations: [SnapshotResourceLocation]
    public let resourceCount: Int
    public let resourceTotalBytes: Int
    public let preparedAt: Date
    public let isStale: Bool
    public let report: AdaptationReport?
    public let catalogAvailability: CatalogAvailability

    public init(
        profileID: UUID,
        sourceRevisionID: UUID,
        target: RuntimeTarget,
        snapshotRevisionID: UUID,
        yaml: Data,
        geoResourceLocations: [SnapshotResourceLocation],
        resourceCount: Int,
        resourceTotalBytes: Int,
        preparedAt: Date,
        isStale: Bool,
        report: AdaptationReport?,
        catalogAvailability: CatalogAvailability
    ) {
        self.profileID = profileID
        self.sourceRevisionID = sourceRevisionID
        self.target = target
        self.snapshotRevisionID = snapshotRevisionID
        self.yaml = yaml
        self.geoResourceLocations = geoResourceLocations
        self.resourceCount = resourceCount
        self.resourceTotalBytes = resourceTotalBytes
        self.preparedAt = preparedAt
        self.isStale = isStale
        self.report = report
        self.catalogAvailability = catalogAvailability
    }
}
