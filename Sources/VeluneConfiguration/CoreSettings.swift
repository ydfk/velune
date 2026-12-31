import CryptoKit
import Foundation

/// 核心运行参数三态覆写开关，语义对齐 Clash Mi / Clash Verge Rev「核心设置」。
public enum CoreOverrideToggle: String, Codable, CaseIterable, Sendable, Identifiable {
    case follow
    case enabled
    case disabled

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .follow: return "跟随配置"
        case .enabled: return "启用"
        case .disabled: return "禁用"
        }
    }
}

/// 日志等级覆写选项。
public enum CoreLogLevelOverride: String, Codable, CaseIterable, Sendable, Identifiable {
    case warning
    case error
    case info
    case debug
    case silent
    case follow

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .warning: return "warning"
        case .error: return "error"
        case .info: return "info"
        case .debug: return "debug"
        case .silent: return "silent"
        case .follow: return "跟随配置"
        }
    }
}

/// DNS 增强模式覆写选项。
public enum CoreDNSModeOverride: String, Codable, CaseIterable, Sendable, Identifiable {
    case fakeIP
    case redirHost
    case autoFakeIP
    case follow

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .fakeIP: return "强制 Fake-IP"
        case .redirHost: return "强制 Redir-Host"
        case .autoFakeIP: return "仅缺省补齐 Fake-IP"
        case .follow: return "跟随配置"
        }
    }
}

/// 全局 TLS 客户端指纹覆写选项。
public enum CoreClientFingerprintOverride: String, Codable, CaseIterable, Sendable, Identifiable {
    case chrome
    case safari
    case firefox
    case ios
    case edge
    case random
    case none
    case follow

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .chrome: return "Chrome"
        case .safari: return "Safari"
        case .firefox: return "Firefox"
        case .ios: return "iOS"
        case .edge: return "Edge"
        case .random: return "随机"
        case .none: return "禁用"
        case .follow: return "跟随配置"
        }
    }
}

/// 进程匹配模式覆写选项。
public enum CoreFindProcessModeOverride: String, Codable, CaseIterable, Sendable, Identifiable {
    case off
    case strict
    case always
    case follow

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .off: return "关闭（省电推荐）"
        case .strict: return "strict"
        case .always: return "always"
        case .follow: return "跟随配置"
        }
    }
}

/// Geo 数据库模式覆写选项。
public enum CoreGeodataModeOverride: String, Codable, CaseIterable, Sendable, Identifiable {
    case follow
    case mmdb
    case dat

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .follow: return "跟随配置（自动 mmap）"
        case .mmdb: return "强制 MMDB"
        case .dat: return "强制 GeoDAT"
        }
    }
}

/// Geo 数据库加载器覆写选项。
public enum CoreGeodataLoaderOverride: String, Codable, CaseIterable, Sendable, Identifiable {
    case memconservative
    case standard
    case follow

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .memconservative: return "省内存模式（默认）"
        case .standard: return "标准高速模式（macOS 推荐）"
        case .follow: return "跟随配置"
        }
    }
}

/// DNS 缓存算法覆写选项。
public enum CoreDNSCacheAlgorithmOverride: String, Codable, CaseIterable, Sendable, Identifiable {
    case arc
    case lru
    case follow

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .arc: return "ARC（默认）"
        case .lru: return "LRU"
        case .follow: return "跟随配置"
        }
    }
}

/// 全局核心覆写设置（iOS 与 macOS 共享，默认直接覆盖配置文件，变更后重新连接触发重新编译生效）。
public struct CoreSettings: Codable, Equatable, Sendable {
    public static let `default` = CoreSettings()
    public static let defaultFakeIPRange = "198.18.0.1/16"
    public static let defaultBootstrapNameservers = ["223.5.5.5", "119.29.29.29"]
    public static let defaultUpstreamNameservers = ["https://doh.pub/dns-query", "https://dns.alidns.com/dns-query", "223.5.5.5", "119.29.29.29"]

    public static let keepAlivePresets: [(seconds: Int, title: String)] = [
        (0, "跟随配置"),
        (15, "15 秒"),
        (30, "30 秒"),
        (60, "60 秒"),
        (120, "120 秒")
    ]

    public static let keepAliveIdlePresets: [(seconds: Int, title: String)] = [
        (0, "跟随配置"),
        (60, "60 秒"),
        (300, "5 分钟"),
        (600, "10 分钟"),
        (1200, "20 分钟")
    ]

    // MARK: 常规与网络
    public var logLevel: CoreLogLevelOverride
    public var ipv6: CoreOverrideToggle
    public var unifiedDelay: CoreOverrideToggle
    public var tcpConcurrent: CoreOverrideToggle
    public var keepAliveIntervalSeconds: Int
    public var keepAliveIdleSeconds: Int
    public var globalClientFingerprint: CoreClientFingerprintOverride
    public var findProcessMode: CoreFindProcessModeOverride
    public var geodataMode: CoreGeodataModeOverride
    public var geodataLoader: CoreGeodataLoaderOverride

    // MARK: DNS 覆写
    public var dnsOverrideEnabled: Bool
    public var dnsEnhancedMode: CoreDNSModeOverride
    public var fakeIPRange: String
    public var dnsUseHosts: CoreOverrideToggle
    public var dnsUseSystemHosts: CoreOverrideToggle
    public var dnsRespectRules: CoreOverrideToggle
    public var dnsPreferH3: CoreOverrideToggle
    public var dnsCacheAlgorithm: CoreDNSCacheAlgorithmOverride
    public var overrideNameservers: Bool
    public var defaultNameservers: [String]
    public var nameservers: [String]
    public var fallbackNameservers: [String]
    public var customFakeIPFilter: [String]

    // MARK: 域名嗅探（Sniffer）
    public var sniffer: CoreOverrideToggle
    public var snifferForceDNSMapping: CoreOverrideToggle
    public var snifferParsePureIP: CoreOverrideToggle
    public var snifferOverrideDestination: CoreOverrideToggle
    public var snifferHTTP: Bool
    public var snifferTLS: Bool
    public var snifferQUIC: Bool

    public init(
        logLevel: CoreLogLevelOverride = .warning,
        ipv6: CoreOverrideToggle = .disabled,
        unifiedDelay: CoreOverrideToggle = .enabled,
        tcpConcurrent: CoreOverrideToggle = .enabled,
        keepAliveIntervalSeconds: Int = 30,
        keepAliveIdleSeconds: Int = 600,
        globalClientFingerprint: CoreClientFingerprintOverride = .chrome,
        findProcessMode: CoreFindProcessModeOverride = .off,
        geodataMode: CoreGeodataModeOverride = .follow,
        geodataLoader: CoreGeodataLoaderOverride = .memconservative,
        dnsOverrideEnabled: Bool = true,
        dnsEnhancedMode: CoreDNSModeOverride = .fakeIP,
        fakeIPRange: String = CoreSettings.defaultFakeIPRange,
        dnsUseHosts: CoreOverrideToggle = .enabled,
        dnsUseSystemHosts: CoreOverrideToggle = .enabled,
        dnsRespectRules: CoreOverrideToggle = .disabled,
        dnsPreferH3: CoreOverrideToggle = .disabled,
        dnsCacheAlgorithm: CoreDNSCacheAlgorithmOverride = .arc,
        overrideNameservers: Bool = false,
        defaultNameservers: [String] = CoreSettings.defaultBootstrapNameservers,
        nameservers: [String] = CoreSettings.defaultUpstreamNameservers,
        fallbackNameservers: [String] = [],
        customFakeIPFilter: [String] = [],
        sniffer: CoreOverrideToggle = .enabled,
        snifferForceDNSMapping: CoreOverrideToggle = .enabled,
        snifferParsePureIP: CoreOverrideToggle = .enabled,
        snifferOverrideDestination: CoreOverrideToggle = .disabled,
        snifferHTTP: Bool = true,
        snifferTLS: Bool = true,
        snifferQUIC: Bool = true
    ) {
        self.logLevel = logLevel
        self.ipv6 = ipv6
        self.unifiedDelay = unifiedDelay
        self.tcpConcurrent = tcpConcurrent
        self.keepAliveIntervalSeconds = Self.clampInterval(keepAliveIntervalSeconds)
        self.keepAliveIdleSeconds = Self.clampIdle(keepAliveIdleSeconds)
        self.globalClientFingerprint = globalClientFingerprint
        self.findProcessMode = findProcessMode
        self.geodataMode = geodataMode
        self.geodataLoader = geodataLoader
        self.dnsOverrideEnabled = dnsOverrideEnabled
        self.dnsEnhancedMode = dnsEnhancedMode
        let trimmedRange = fakeIPRange.trimmingCharacters(in: .whitespacesAndNewlines)
        self.fakeIPRange = trimmedRange.isEmpty ? Self.defaultFakeIPRange : trimmedRange
        self.dnsUseHosts = dnsUseHosts
        self.dnsUseSystemHosts = dnsUseSystemHosts
        self.dnsRespectRules = dnsRespectRules
        self.dnsPreferH3 = dnsPreferH3
        self.dnsCacheAlgorithm = dnsCacheAlgorithm
        self.overrideNameservers = overrideNameservers
        self.defaultNameservers = Self.normalizeLines(defaultNameservers)
        self.nameservers = Self.normalizeLines(nameservers)
        self.fallbackNameservers = Self.normalizeLines(fallbackNameservers)
        self.customFakeIPFilter = Self.normalizeLines(customFakeIPFilter)
        self.sniffer = sniffer
        self.snifferForceDNSMapping = snifferForceDNSMapping
        self.snifferParsePureIP = snifferParsePureIP
        self.snifferOverrideDestination = snifferOverrideDestination
        self.snifferHTTP = snifferHTTP
        self.snifferTLS = snifferTLS
        self.snifferQUIC = snifferQUIC
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let d = CoreSettings.default
        self.init(
            logLevel: try container.decodeIfPresent(CoreLogLevelOverride.self, forKey: .logLevel) ?? d.logLevel,
            ipv6: try container.decodeIfPresent(CoreOverrideToggle.self, forKey: .ipv6) ?? d.ipv6,
            unifiedDelay: try container.decodeIfPresent(CoreOverrideToggle.self, forKey: .unifiedDelay) ?? d.unifiedDelay,
            tcpConcurrent: try container.decodeIfPresent(CoreOverrideToggle.self, forKey: .tcpConcurrent) ?? d.tcpConcurrent,
            keepAliveIntervalSeconds: try container.decodeIfPresent(Int.self, forKey: .keepAliveIntervalSeconds) ?? d.keepAliveIntervalSeconds,
            keepAliveIdleSeconds: try container.decodeIfPresent(Int.self, forKey: .keepAliveIdleSeconds) ?? d.keepAliveIdleSeconds,
            globalClientFingerprint: try container.decodeIfPresent(CoreClientFingerprintOverride.self, forKey: .globalClientFingerprint) ?? d.globalClientFingerprint,
            findProcessMode: try container.decodeIfPresent(CoreFindProcessModeOverride.self, forKey: .findProcessMode) ?? d.findProcessMode,
            geodataMode: try container.decodeIfPresent(CoreGeodataModeOverride.self, forKey: .geodataMode) ?? d.geodataMode,
            geodataLoader: try container.decodeIfPresent(CoreGeodataLoaderOverride.self, forKey: .geodataLoader) ?? d.geodataLoader,
            dnsOverrideEnabled: try container.decodeIfPresent(Bool.self, forKey: .dnsOverrideEnabled) ?? d.dnsOverrideEnabled,
            dnsEnhancedMode: try container.decodeIfPresent(CoreDNSModeOverride.self, forKey: .dnsEnhancedMode) ?? d.dnsEnhancedMode,
            fakeIPRange: try container.decodeIfPresent(String.self, forKey: .fakeIPRange) ?? d.fakeIPRange,
            dnsUseHosts: try container.decodeIfPresent(CoreOverrideToggle.self, forKey: .dnsUseHosts) ?? d.dnsUseHosts,
            dnsUseSystemHosts: try container.decodeIfPresent(CoreOverrideToggle.self, forKey: .dnsUseSystemHosts) ?? d.dnsUseSystemHosts,
            dnsRespectRules: try container.decodeIfPresent(CoreOverrideToggle.self, forKey: .dnsRespectRules) ?? d.dnsRespectRules,
            dnsPreferH3: try container.decodeIfPresent(CoreOverrideToggle.self, forKey: .dnsPreferH3) ?? d.dnsPreferH3,
            dnsCacheAlgorithm: try container.decodeIfPresent(CoreDNSCacheAlgorithmOverride.self, forKey: .dnsCacheAlgorithm) ?? d.dnsCacheAlgorithm,
            overrideNameservers: try container.decodeIfPresent(Bool.self, forKey: .overrideNameservers) ?? d.overrideNameservers,
            defaultNameservers: try container.decodeIfPresent([String].self, forKey: .defaultNameservers) ?? d.defaultNameservers,
            nameservers: try container.decodeIfPresent([String].self, forKey: .nameservers) ?? d.nameservers,
            fallbackNameservers: try container.decodeIfPresent([String].self, forKey: .fallbackNameservers) ?? d.fallbackNameservers,
            customFakeIPFilter: try container.decodeIfPresent([String].self, forKey: .customFakeIPFilter) ?? d.customFakeIPFilter,
            sniffer: try container.decodeIfPresent(CoreOverrideToggle.self, forKey: .sniffer) ?? d.sniffer,
            snifferForceDNSMapping: try container.decodeIfPresent(CoreOverrideToggle.self, forKey: .snifferForceDNSMapping) ?? d.snifferForceDNSMapping,
            snifferParsePureIP: try container.decodeIfPresent(CoreOverrideToggle.self, forKey: .snifferParsePureIP) ?? d.snifferParsePureIP,
            snifferOverrideDestination: try container.decodeIfPresent(CoreOverrideToggle.self, forKey: .snifferOverrideDestination) ?? d.snifferOverrideDestination,
            snifferHTTP: try container.decodeIfPresent(Bool.self, forKey: .snifferHTTP) ?? d.snifferHTTP,
            snifferTLS: try container.decodeIfPresent(Bool.self, forKey: .snifferTLS) ?? d.snifferTLS,
            snifferQUIC: try container.decodeIfPresent(Bool.self, forKey: .snifferQUIC) ?? d.snifferQUIC
        )
    }

    public static func clampInterval(_ seconds: Int) -> Int {
        seconds <= 0 ? 0 : min(max(seconds, 5), 600)
    }

    public static func clampIdle(_ seconds: Int) -> Int {
        seconds <= 0 ? 0 : min(max(seconds, 15), 3600)
    }

    public static func normalizeLines(_ entries: [String]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for raw in entries {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, seen.insert(trimmed).inserted else { continue }
            result.append(trimmed)
        }
        return result
    }

    public static func parseMultiline(_ text: String) -> [String] {
        normalizeLines(text.components(separatedBy: .newlines))
    }

    public var clampedKeepAliveIntervalSeconds: Int {
        Self.clampInterval(keepAliveIntervalSeconds)
    }

    public var clampedKeepAliveIdleSeconds: Int {
        Self.clampIdle(keepAliveIdleSeconds)
    }

    public var normalizedFakeIPRange: String {
        let trimmed = fakeIPRange.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? Self.defaultFakeIPRange : trimmed
    }

    /// 确定性摘要字符串，参与运行版本 ID 与缓存校验。
    public var digest: String {
        let canonical = [
            "core-settings-v3",
            "logLevel=\(logLevel.rawValue)",
            "ipv6=\(ipv6.rawValue)",
            "unifiedDelay=\(unifiedDelay.rawValue)",
            "tcpConcurrent=\(tcpConcurrent.rawValue)",
            "keepAlive=\(clampedKeepAliveIntervalSeconds)",
            "keepAliveIdle=\(clampedKeepAliveIdleSeconds)",
            "fp=\(globalClientFingerprint.rawValue)",
            "findProcess=\(findProcessMode.rawValue)",
            "geodataMode=\(geodataMode.rawValue)",
            "geodataLoader=\(geodataLoader.rawValue)",
            "dnsOverride=\(dnsOverrideEnabled)",
            "dnsMode=\(dnsEnhancedMode.rawValue)",
            "fakeIPRange=\(normalizedFakeIPRange)",
            "useHosts=\(dnsUseHosts.rawValue)",
            "useSystemHosts=\(dnsUseSystemHosts.rawValue)",
            "respectRules=\(dnsRespectRules.rawValue)",
            "preferH3=\(dnsPreferH3.rawValue)",
            "dnsCache=\(dnsCacheAlgorithm.rawValue)",
            "overrideNS=\(overrideNameservers)",
            "defaultNS=\(Self.normalizeLines(defaultNameservers).joined(separator: ","))",
            "ns=\(Self.normalizeLines(nameservers).joined(separator: ","))",
            "fallbackNS=\(Self.normalizeLines(fallbackNameservers).joined(separator: ","))",
            "fakeIPFilter=\(Self.normalizeLines(customFakeIPFilter).joined(separator: ","))",
            "sniffer=\(sniffer.rawValue)",
            "snifferForceDNS=\(snifferForceDNSMapping.rawValue)",
            "snifferPureIP=\(snifferParsePureIP.rawValue)",
            "snifferOverride=\(snifferOverrideDestination.rawValue)",
            "snifferHTTP=\(snifferHTTP)",
            "snifferTLS=\(snifferTLS)",
            "snifferQUIC=\(snifferQUIC)"
        ].joined(separator: "\n")
        return SHA256.hash(data: Data(canonical.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// 供 Go 编译桥接直接解析的 JSON 载荷。
    public var compilerOptionsJSON: Data {
        struct Payload: Encodable {
            let logLevel: String
            let ipv6: String
            let unifiedDelay: String
            let tcpConcurrent: String
            let keepAliveIntervalSeconds: Int
            let keepAliveIdleSeconds: Int
            let globalClientFingerprint: String
            let findProcessMode: String
            let geodataMode: String
            let geodataLoader: String
            let dnsOverrideEnabled: Bool
            let dnsEnhancedMode: String
            let fakeIPRange: String
            let dnsUseHosts: String
            let dnsUseSystemHosts: String
            let dnsRespectRules: String
            let dnsPreferH3: String
            let dnsCacheAlgorithm: String
            let overrideNameservers: Bool
            let defaultNameservers: [String]
            let nameservers: [String]
            let fallbackNameservers: [String]
            let customFakeIPFilter: [String]
            let sniffer: String
            let snifferForceDNSMapping: String
            let snifferParsePureIP: String
            let snifferOverrideDestination: String
            let snifferHTTP: Bool
            let snifferTLS: Bool
            let snifferQUIC: Bool
        }
        let payload = Payload(
            logLevel: logLevel.rawValue,
            ipv6: ipv6.rawValue,
            unifiedDelay: unifiedDelay.rawValue,
            tcpConcurrent: tcpConcurrent.rawValue,
            keepAliveIntervalSeconds: clampedKeepAliveIntervalSeconds,
            keepAliveIdleSeconds: clampedKeepAliveIdleSeconds,
            globalClientFingerprint: globalClientFingerprint.rawValue,
            findProcessMode: findProcessMode.rawValue,
            geodataMode: geodataMode.rawValue,
            geodataLoader: geodataLoader.rawValue,
            dnsOverrideEnabled: dnsOverrideEnabled,
            dnsEnhancedMode: dnsEnhancedMode.rawValue,
            fakeIPRange: normalizedFakeIPRange,
            dnsUseHosts: dnsUseHosts.rawValue,
            dnsUseSystemHosts: dnsUseSystemHosts.rawValue,
            dnsRespectRules: dnsRespectRules.rawValue,
            dnsPreferH3: dnsPreferH3.rawValue,
            dnsCacheAlgorithm: dnsCacheAlgorithm.rawValue,
            overrideNameservers: overrideNameservers,
            defaultNameservers: Self.normalizeLines(defaultNameservers),
            nameservers: Self.normalizeLines(nameservers),
            fallbackNameservers: Self.normalizeLines(fallbackNameservers),
            customFakeIPFilter: Self.normalizeLines(customFakeIPFilter),
            sniffer: sniffer.rawValue,
            snifferForceDNSMapping: snifferForceDNSMapping.rawValue,
            snifferParsePureIP: snifferParsePureIP.rawValue,
            snifferOverrideDestination: snifferOverrideDestination.rawValue,
            snifferHTTP: snifferHTTP,
            snifferTLS: snifferTLS,
            snifferQUIC: snifferQUIC
        )
        return (try? JSONEncoder().encode(payload)) ?? Data("{}".utf8)
    }

    public var summaryText: String {
        let ipv6Part: String
        switch ipv6 {
        case .disabled: ipv6Part = "IPv6 关"
        case .enabled: ipv6Part = "IPv6 开"
        case .follow: ipv6Part = "IPv6 跟随"
        }
        let dnsPart: String
        if !dnsOverrideEnabled {
            dnsPart = "DNS 跟随"
        } else {
            switch dnsEnhancedMode {
            case .fakeIP: dnsPart = "Fake-IP"
            case .redirHost: dnsPart = "Redir-Host"
            case .autoFakeIP: dnsPart = "自动 Fake-IP"
            case .follow: dnsPart = "DNS 跟随"
            }
        }
        let snifferPart: String
        switch sniffer {
        case .enabled: snifferPart = "嗅探开"
        case .disabled: snifferPart = "嗅探关"
        case .follow: snifferPart = "嗅探跟随"
        }
        return "\(ipv6Part) · \(dnsPart) · \(snifferPart)"
    }
}

/// 核心设置本地持久化存储（不含任何订阅 URL、节点或凭据）。
public enum CoreSettingsStore {
    public static let storageKey = "velune.core.settings.v1"

    public static func load(from defaults: UserDefaults = .standard) -> CoreSettings {
        guard let data = defaults.data(forKey: storageKey),
              let decoded = try? JSONDecoder().decode(CoreSettings.self, from: data) else {
            return .default
        }
        return decoded
    }

    public static func save(_ settings: CoreSettings, to defaults: UserDefaults = .standard) {
        var normalized = settings
        normalized.keepAliveIntervalSeconds = settings.clampedKeepAliveIntervalSeconds
        normalized.keepAliveIdleSeconds = settings.clampedKeepAliveIdleSeconds
        normalized.fakeIPRange = settings.normalizedFakeIPRange
        normalized.defaultNameservers = CoreSettings.normalizeLines(settings.defaultNameservers)
        normalized.nameservers = CoreSettings.normalizeLines(settings.nameservers)
        normalized.fallbackNameservers = CoreSettings.normalizeLines(settings.fallbackNameservers)
        normalized.customFakeIPFilter = CoreSettings.normalizeLines(settings.customFakeIPFilter)
        if let encoded = try? JSONEncoder().encode(normalized) {
            defaults.set(encoded, forKey: storageKey)
        }
    }

    public static func reset(in defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: storageKey)
    }
}
