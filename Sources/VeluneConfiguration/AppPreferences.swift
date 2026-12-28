import Foundation

/// 应用外观模式（双端共享）。
public enum AppAppearanceMode: String, Codable, CaseIterable, Sendable, Identifiable {
    case system
    case light
    case dark

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .system: return "跟随系统"
        case .light: return "浅色"
        case .dark: return "深色"
        }
    }
}

/// macOS 原生 TUN 协议栈类型（对应 Mihomo sing_tun Stack）。
public enum MacTunStack: String, Codable, CaseIterable, Sendable, Identifiable {
    case mixed
    case system
    case gvisor

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .mixed: return "Mixed（推荐）"
        case .system: return "System"
        case .gvisor: return "gVisor"
        }
    }
}

/// 应用级通用偏好设置（外观、延迟测试、macOS 启动行为、菜单栏与系统代理绕过列表）。
/// 仅保存界面与行为偏好，不含订阅地址、节点凭据或密钥。
public struct AppPreferences: Codable, Equatable, Sendable {
    public static let `default` = AppPreferences()
    public static let defaultDelayTestURL = "https://www.gstatic.com/generate_204"
    public static let defaultDelayTestTimeoutMs = 5000

    public static let delayTestURLPresets: [(title: String, url: String)] = [
        ("gstatic (HTTPS)", "https://www.gstatic.com/generate_204"),
        ("Cloudflare", "https://cp.cloudflare.com/generate_204"),
        ("gstatic (HTTP)", "http://www.gstatic.com/generate_204"),
        ("Apple Captive", "http://captive.apple.com/hotspot-detect.html")
    ]

    public static let delayTestTimeoutPresets: [Int] = [2000, 3000, 5000, 8000, 10000]
    public static let tunMTUPresets: [Int] = [9000, 4064, 1500, 1400]

    /// 对齐 Clash Verge Rev 的 macOS 默认系统代理绕过列表。
    public static let defaultSystemProxyBypassDomains: [String] = [
        "127.0.0.1",
        "192.168.0.0/16",
        "10.0.0.0/8",
        "172.16.0.0/12",
        "100.64.0.0/10",
        "localhost",
        "*.local",
        "*.crashlytics.com",
        "<local>"
    ]

    public var appearance: AppAppearanceMode
    public var delayTestURL: String
    public var delayTestTimeoutMs: Int
    public var autoConnectOnLaunch: Bool
    public var showMenuBarSpeed: Bool
    public var useSystemProxyBypass: Bool
    public var systemProxyBypassDomains: [String]
    public var tunStack: MacTunStack
    public var tunMTU: Int
    public var tunStrictRoute: Bool
    public var tunEnableMixedPort: Bool

    public init(
        appearance: AppAppearanceMode = .system,
        delayTestURL: String = AppPreferences.defaultDelayTestURL,
        delayTestTimeoutMs: Int = AppPreferences.defaultDelayTestTimeoutMs,
        autoConnectOnLaunch: Bool = false,
        showMenuBarSpeed: Bool = false,
        useSystemProxyBypass: Bool = true,
        systemProxyBypassDomains: [String] = AppPreferences.defaultSystemProxyBypassDomains,
        tunStack: MacTunStack = .mixed,
        tunMTU: Int = 9000,
        tunStrictRoute: Bool = true,
        tunEnableMixedPort: Bool = true
    ) {
        self.appearance = appearance
        self.delayTestURL = Self.normalizeDelayTestURL(delayTestURL) ?? Self.defaultDelayTestURL
        self.delayTestTimeoutMs = Self.clampTimeout(delayTestTimeoutMs)
        self.autoConnectOnLaunch = autoConnectOnLaunch
        self.showMenuBarSpeed = showMenuBarSpeed
        self.useSystemProxyBypass = useSystemProxyBypass
        self.systemProxyBypassDomains = Self.normalizeBypassDomains(systemProxyBypassDomains)
        self.tunStack = tunStack
        self.tunMTU = Self.clampMTU(tunMTU)
        self.tunStrictRoute = tunStrictRoute
        self.tunEnableMixedPort = tunEnableMixedPort
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let d = AppPreferences.default
        self.init(
            appearance: try container.decodeIfPresent(AppAppearanceMode.self, forKey: .appearance) ?? d.appearance,
            delayTestURL: try container.decodeIfPresent(String.self, forKey: .delayTestURL) ?? d.delayTestURL,
            delayTestTimeoutMs: try container.decodeIfPresent(Int.self, forKey: .delayTestTimeoutMs) ?? d.delayTestTimeoutMs,
            autoConnectOnLaunch: try container.decodeIfPresent(Bool.self, forKey: .autoConnectOnLaunch) ?? d.autoConnectOnLaunch,
            showMenuBarSpeed: try container.decodeIfPresent(Bool.self, forKey: .showMenuBarSpeed) ?? d.showMenuBarSpeed,
            useSystemProxyBypass: try container.decodeIfPresent(Bool.self, forKey: .useSystemProxyBypass) ?? d.useSystemProxyBypass,
            systemProxyBypassDomains: try container.decodeIfPresent([String].self, forKey: .systemProxyBypassDomains) ?? d.systemProxyBypassDomains,
            tunStack: try container.decodeIfPresent(MacTunStack.self, forKey: .tunStack) ?? d.tunStack,
            tunMTU: try container.decodeIfPresent(Int.self, forKey: .tunMTU) ?? d.tunMTU,
            tunStrictRoute: try container.decodeIfPresent(Bool.self, forKey: .tunStrictRoute) ?? d.tunStrictRoute,
            tunEnableMixedPort: try container.decodeIfPresent(Bool.self, forKey: .tunEnableMixedPort) ?? d.tunEnableMixedPort
        )
    }

    public var clampedTunMTU: Int {
        Self.clampMTU(tunMTU)
    }

    public static func clampMTU(_ mtu: Int) -> Int {
        min(max(mtu, 1280), 9000)
    }

    public var clampedDelayTestTimeoutMs: Int {
        Self.clampTimeout(delayTestTimeoutMs)
    }

    public var normalizedDelayTestURL: String {
        Self.normalizeDelayTestURL(delayTestURL) ?? Self.defaultDelayTestURL
    }

    public var normalizedBypassDomains: [String] {
        Self.normalizeBypassDomains(systemProxyBypassDomains)
    }

    public static func clampTimeout(_ milliseconds: Int) -> Int {
        min(max(milliseconds, 500), 10000)
    }

    /// 校验并规范化测速链接：仅允许不含用户信息的 HTTP/HTTPS 地址且包含非空主机名。
    public static func normalizeDelayTestURL(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed.utf8.count <= 4096,
              let components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = components.host,
              !host.isEmpty,
              components.user == nil,
              components.password == nil else {
            return nil
        }
        return trimmed
    }

    public static func normalizeBypassDomains(_ entries: [String]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for raw in entries {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty,
                  !trimmed.contains(where: { $0 == "\n" || $0 == "\r" || $0 == "\0" }),
                  seen.insert(trimmed).inserted else {
                continue
            }
            result.append(trimmed)
        }
        return result
    }

    /// 支持按换行或英文逗号分隔解析系统代理绕过域名/网段。
    public static func parseBypassDomains(_ text: String) -> [String] {
        let separators = CharacterSet.newlines.union(CharacterSet(charactersIn: ","))
        return normalizeBypassDomains(text.components(separatedBy: separators))
    }
}

/// 应用偏好本地持久化存储。
public enum AppPreferencesStore {
    public static let storageKey = "velune.app.preferences.v1"

    public static func load(from defaults: UserDefaults = .standard) -> AppPreferences {
        guard let data = defaults.data(forKey: storageKey),
              let decoded = try? JSONDecoder().decode(AppPreferences.self, from: data) else {
            return .default
        }
        return decoded
    }

    public static func save(_ preferences: AppPreferences, to defaults: UserDefaults = .standard) {
        let normalized = AppPreferences(
            appearance: preferences.appearance,
            delayTestURL: preferences.delayTestURL,
            delayTestTimeoutMs: preferences.delayTestTimeoutMs,
            autoConnectOnLaunch: preferences.autoConnectOnLaunch,
            showMenuBarSpeed: preferences.showMenuBarSpeed,
            useSystemProxyBypass: preferences.useSystemProxyBypass,
            systemProxyBypassDomains: preferences.systemProxyBypassDomains,
            tunStack: preferences.tunStack,
            tunMTU: preferences.tunMTU,
            tunStrictRoute: preferences.tunStrictRoute,
            tunEnableMixedPort: preferences.tunEnableMixedPort
        )
        if let encoded = try? JSONEncoder().encode(normalized) {
            defaults.set(encoded, forKey: storageKey)
        }
    }

    public static func reset(in defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: storageKey)
    }
}
