#if os(macOS)
import Foundation
import Security

@objc(VeluneProxyIPC) protocol VeluneProxyIPC {
    func inspect(_ reply: @escaping (Data?) -> Void)
    func apply(_ port: Int, attemptID: String, reply: @escaping (Data?) -> Void)
    func apply(_ port: Int, attemptID: String, bypassDomains: [String], reply: @escaping (Data?) -> Void)
    func restore(_ expectedPort: Int, reply: @escaping (Data?) -> Void)
}

enum ProxyIPC {
    static let name = "group.dev.velune.shared.proxy"
    static let fallbackTeamIdentifier = "B6AA23TY3H"

    /// 动态读取当前已签名进程的 Team ID，避免重新签名或切换证书后 XPC 校验死锁。
    static func currentTeamIdentifier() -> String? {
        var selfCode: SecCode?
        guard SecCodeCopySelf([], &selfCode) == errSecSuccess, let selfCode else { return nil }
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(selfCode, [], &staticCode) == errSecSuccess, let staticCode else { return nil }
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let dict = info as? [String: Any],
              let team = dict[kSecCodeInfoTeamIdentifier as String] as? String,
              !team.isEmpty else {
            return nil
        }
        return team
    }

    static func requirement(_ id: String, teamIdentifier: String? = currentTeamIdentifier()) -> String {
        let team = (teamIdentifier?.isEmpty == false ? teamIdentifier : nil) ?? fallbackTeamIdentifier
        return "anchor apple generic and identifier \"\(id)\" and certificate leaf[subject.OU] = \"\(team)\""
    }
}

enum ProxyResult: Int, Error, Codable {
    case ok
    case authorizationDenied
    case preferencesLockFailed
    case noNetwork
    case conflict
    case writeFailed
    case commitFailed
    case applyFailed
    case readbackMismatch
    case agentUnavailable
    case approvalRequired
    case restoreFailed
    case coreFailed
    case inactive
    case managedPolicyRestricted

    var code: String {
        switch self {
        case .ok: return "ok"
        case .authorizationDenied: return "authorizationDenied"
        case .preferencesLockFailed: return "preferencesLockFailed"
        case .noNetwork: return "noNetwork"
        case .conflict: return "conflict"
        case .writeFailed: return "writeFailed"
        case .commitFailed: return "commitFailed"
        case .applyFailed: return "applyFailed"
        case .readbackMismatch: return "readbackMismatch"
        case .agentUnavailable: return "agentUnavailable"
        case .approvalRequired: return "approvalRequired"
        case .restoreFailed: return "restoreFailed"
        case .coreFailed: return "coreFailed"
        case .inactive: return "inactive"
        case .managedPolicyRestricted: return "managedPolicyRestricted"
        }
    }

    var message: String {
        switch self {
        case .ok: return ""
        case .inactive: return "当前网络未使用微澜的系统代理。请检查网络或代理设置，断开后重新连接。"
        case .authorizationDenied: return "未获准更改系统代理。请在系统授权窗口确认。"
        case .preferencesLockFailed: return "无法锁定系统网络设置，可能有其他设置窗口正在修改代理，请稍后重试。"
        case .noNetwork: return "没有可用的主网络服务。请检查 Wi-Fi 或有线网络。"
        case .conflict: return "此网络已启用其他代理或自动配置。请先确认并关闭它，再启用微澜系统代理。"
        case .writeFailed: return "写入系统代理失败，未能建立代理会话。"
        case .commitFailed: return "提交系统代理变更失败，原网络设置未改变。"
        case .applyFailed: return "应用系统代理设置失败，请检查网络服务状态。"
        case .readbackMismatch: return "系统回读的代理端口与本次会话不一致，已尝试恢复。"
        case .agentUnavailable: return "无法连接代理助手。请从「应用程序」启动新版微澜，检查「登录项与扩展」中的后台权限。"
        case .approvalRequired: return "请在「系统设置 → 通用 → 登录项与扩展」允许微澜的后台项目，然后重新连接。"
        case .restoreFailed: return "系统代理尚未恢复。为避免断网，已保留本地监听。请重试恢复，或在「系统设置 → 网络 → 详细信息 → 代理」核对网页代理和安全网页代理。"
        case .coreFailed: return "本机代理内核未能启动。请检查当前配置和资源。"
        case .managedPolicyRestricted: return "当前网络代理受组织管理策略限制，微澜无法修改。"
        }
    }
}

struct ProxyInspectionReport: Codable, Equatable {
    let hasPrimaryService: Bool
    let primaryServiceID: String?
    let hasConflict: Bool
    let conflictKinds: [String]
    let pendingLeasePort: Int?
    let pendingLeaseService: String?
    let appliedMatchesLease: Bool
    let errorResult: Int?

    init(
        hasPrimaryService: Bool,
        primaryServiceID: String?,
        hasConflict: Bool,
        conflictKinds: [String],
        pendingLeasePort: Int? = nil,
        pendingLeaseService: String? = nil,
        appliedMatchesLease: Bool = false,
        errorResult: Int? = nil
    ) {
        self.hasPrimaryService = hasPrimaryService
        self.primaryServiceID = primaryServiceID
        self.hasConflict = hasConflict
        self.conflictKinds = conflictKinds
        self.pendingLeasePort = pendingLeasePort
        self.pendingLeaseService = pendingLeaseService
        self.appliedMatchesLease = appliedMatchesLease
        self.errorResult = errorResult
    }
}

struct ProxyOperationReply: Codable, Equatable {
    let result: Int
    let osStatus: Int32?
    let scErrorCode: Int32?
    let serviceID: String?
    let appliedPort: Int?
    let stage: String

    init(
        result: ProxyResult,
        osStatus: Int32? = nil,
        scErrorCode: Int32? = nil,
        serviceID: String? = nil,
        appliedPort: Int? = nil,
        stage: String
    ) {
        self.result = result.rawValue
        self.osStatus = osStatus
        self.scErrorCode = scErrorCode
        self.serviceID = serviceID
        self.appliedPort = appliedPort
        self.stage = stage
    }

    var proxyResult: ProxyResult {
        ProxyResult(rawValue: result) ?? .writeFailed
    }
}

// 只恢复自己接管的字段，保留运行期间用户对其他字段的修改。
struct ProxyLease {
    let service: String
    let port: Int
    let previous: [String: Any]
    let bypassDomains: [String]?
    static let protocols = ["HTTP", "HTTPS"]
    static let conflictKeys = ["HTTPEnable", "HTTPSEnable", "SOCKSEnable", "ProxyAutoConfigEnable", "ProxyAutoDiscoveryEnable"]
    static let keys = protocols.flatMap { [$0 + "Enable", $0 + "Proxy", $0 + "Port"] }
    static let bypassKeys = ["ExceptionsList", "ExcludeSimpleHostnames"]

    static func detectedConflicts(in existing: [String: Any]) -> [String] {
        conflictKeys.filter { (existing[$0] as? NSNumber)?.boolValue == true }
    }

    init(service: String, port: Int, existing: [String: Any], bypassDomains: [String]? = nil) throws {
        guard Self.detectedConflicts(in: existing).isEmpty else { throw ProxyResult.conflict }
        guard !service.isEmpty, (1024...65535).contains(port) else { throw ProxyResult.writeFailed }
        self.service = service
        self.port = port
        let normalizedBypass = bypassDomains.flatMap { $0.isEmpty ? nil : $0 }
        self.bypassDomains = normalizedBypass
        let allowedKeys = normalizedBypass != nil ? (Self.keys + Self.bypassKeys) : Self.keys
        previous = existing.filter { allowedKeys.contains($0.key) }
    }

    /// 供恢复历史租约时使用（不做新冲突拒绝）。
    init(restoringService service: String, port: Int, previous: [String: Any], bypassDomains: [String]? = nil) throws {
        guard !service.isEmpty, (1024...65535).contains(port) else { throw ProxyResult.restoreFailed }
        self.service = service
        self.port = port
        let normalizedBypass = bypassDomains.flatMap { $0.isEmpty ? nil : $0 }
        self.bypassDomains = normalizedBypass
        let allowedKeys = normalizedBypass != nil ? (Self.keys + Self.bypassKeys) : Self.keys
        self.previous = previous.filter { allowedKeys.contains($0.key) }
    }

    static func isApplied(_ settings: [String: Any], port: Int) -> Bool {
        protocols.allSatisfy { kind in
            (settings[kind + "Enable"] as? NSNumber)?.boolValue == true &&
            settings[kind + "Proxy"] as? String == "127.0.0.1" &&
            settings[kind + "Port"] as? Int == port
        }
    }

    static func matchesAnyField(_ settings: [String: Any], port: Int) -> Bool {
        protocols.contains { kind in
            settings[kind + "Proxy"] as? String == "127.0.0.1" &&
            settings[kind + "Port"] as? Int == port
        }
    }

    func enabled(_ settings: [String: Any]) -> [String: Any] {
        var next = settings
        for kind in Self.protocols {
            next[kind + "Enable"] = 1
            next[kind + "Proxy"] = "127.0.0.1"
            next[kind + "Port"] = port
        }
        if let bypassDomains, !bypassDomains.isEmpty {
            next["ExceptionsList"] = bypassDomains
            next["ExcludeSimpleHostnames"] = 1
        }
        return next
    }

    func restoring(_ settings: [String: Any]) -> [String: Any] {
        var next = settings
        for kind in Self.protocols {
            guard settings[kind + "Proxy"] as? String == "127.0.0.1",
                  settings[kind + "Port"] as? Int == port else { continue }
            for suffix in ["Enable", "Proxy", "Port"] {
                let key = kind + suffix
                next[key] = previous[key]
            }
        }
        if let bypassDomains, !bypassDomains.isEmpty,
           let currentBypass = settings["ExceptionsList"] as? [String],
           currentBypass == bypassDomains {
            next["ExceptionsList"] = previous["ExceptionsList"]
            next["ExcludeSimpleHostnames"] = previous["ExcludeSimpleHostnames"]
        }
        return next
    }
}
#endif
