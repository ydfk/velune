#if os(macOS)
import Foundation

/// 宿主与特权 TUN 守护进程（VeluneTunDaemon）之间的受控 XPC 协议。
@objc(VeluneTunIPC) protocol VeluneTunIPC {
    func inspect(_ reply: @escaping (Data?) -> Void)
    func startWithYaml(_ yaml: Data, resourceMetadata: Data, resourceHandles: [FileHandle], optionsData: Data, reply: @escaping (Data?) -> Void)
    func setTunEnabled(_ enabled: Bool, optionsData: Data, reply: @escaping (Data?) -> Void)
    func control(_ requestData: Data, reply: @escaping (Data?) -> Void)
    func stop(_ reply: @escaping (Data?) -> Void)
}

enum TunIPC {
    static let name = "group.dev.velune.shared.tun"
    static let daemonIdentifier = "dev.velune.tun"
    static let plistName = "dev.velune.tun.plist"
    static let maxSingleResourceBytes = 64 * 1024 * 1024
    static let maxTotalResourceBytes = 128 * 1024 * 1024
    // 必须与 CoreControlCodec.maximumBytes 及 CoreBridge.MaxControlSize（12288）严格一致。
    static let maxControlReplyBytes = 12 * 1024

    static func makeInterface() -> NSXPCInterface {
        let interface = NSXPCInterface(with: VeluneTunIPC.self)
        let handleClasses = NSSet(objects: NSArray.self, FileHandle.self) as! Set<AnyHashable>
        interface.setClasses(
            handleClasses,
            for: #selector(VeluneTunIPC.startWithYaml(_:resourceMetadata:resourceHandles:optionsData:reply:)),
            argumentIndex: 2,
            ofReply: false
        )
        return interface
    }

    /// 仅允许单层安全文件名，拒绝路径分隔符、控制字符与目录穿越。
    static func isSafeResourceFilename(_ name: String) -> Bool {
        guard !name.isEmpty, name.utf8.count <= 128, name != ".", name != "..", !name.contains("..") else {
            return false
        }
        return name.utf8.allSatisfy { byte in
            (byte >= 48 && byte <= 57) || // 0-9
            (byte >= 65 && byte <= 90) || // A-Z
            (byte >= 97 && byte <= 122) || // a-z
            byte == 45 || byte == 46 || byte == 95 // - . _
        }
    }
}

struct TunResourceTransfer: Codable, Equatable, Sendable {
    let filename: String
    let byteCount: Int
    let digest: String
}

struct TunStartOptions: Codable, Equatable, Sendable {
    var stack: String
    var mtu: Int
    var strictRoute: Bool
    var enableMixedPort: Bool
    var mixedPort: Int
    var allowLAN: Bool
    var tunEnabled: Bool

    init(
        stack: String = "mixed",
        mtu: Int = 9000,
        strictRoute: Bool = true,
        enableMixedPort: Bool = true,
        mixedPort: Int = 0,
        allowLAN: Bool = false,
        tunEnabled: Bool = true
    ) {
        self.stack = stack
        self.mtu = min(max(mtu, 1280), 9000)
        self.strictRoute = strictRoute
        self.enableMixedPort = enableMixedPort
        self.mixedPort = (mixedPort == 0 || (1024...65535).contains(mixedPort)) ? mixedPort : 0
        self.allowLAN = allowLAN
        self.tunEnabled = tunEnabled
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            stack: try container.decodeIfPresent(String.self, forKey: .stack) ?? "mixed",
            mtu: try container.decodeIfPresent(Int.self, forKey: .mtu) ?? 9000,
            strictRoute: try container.decodeIfPresent(Bool.self, forKey: .strictRoute) ?? true,
            enableMixedPort: try container.decodeIfPresent(Bool.self, forKey: .enableMixedPort) ?? true,
            mixedPort: try container.decodeIfPresent(Int.self, forKey: .mixedPort) ?? 0,
            allowLAN: try container.decodeIfPresent(Bool.self, forKey: .allowLAN) ?? false,
            tunEnabled: try container.decodeIfPresent(Bool.self, forKey: .tunEnabled) ?? true
        )
    }
}

enum TunDaemonResult: Int, Error, Codable, Sendable {
    case ok
    case invalidConfiguration
    case alreadyRunning
    case permissionDenied
    case resourceValidationFailed
    case startFailed
    case daemonUnavailable
    case approvalRequired
    case ownerBusy
    case notRunning
    case unsupported

    var code: String {
        switch self {
        case .ok: return "ok"
        case .invalidConfiguration: return "invalidConfiguration"
        case .alreadyRunning: return "alreadyRunning"
        case .permissionDenied: return "permissionDenied"
        case .resourceValidationFailed: return "resourceValidationFailed"
        case .startFailed: return "startFailed"
        case .daemonUnavailable: return "daemonUnavailable"
        case .approvalRequired: return "approvalRequired"
        case .ownerBusy: return "ownerBusy"
        case .notRunning: return "notRunning"
        case .unsupported: return "unsupported"
        }
    }

    var message: String {
        switch self {
        case .ok: return ""
        case .invalidConfiguration: return "配置无效或未启用 DNS，无法启动 TUN 模式。"
        case .alreadyRunning: return "上一次 TUN 会话仍在运行，请先断开后重试。"
        case .permissionDenied: return "TUN 服务缺少管理员权限，请在「系统设置 → 通用 → 登录项与扩展」中确认微澜后台服务。"
        case .resourceValidationFailed: return "传递到 TUN 服务的 Geo 或规则资源校验失败，请重新准备配置资源。"
        case .startFailed: return "TUN 虚拟网卡未能启动，请检查网络状态或尝试切换协议栈。"
        case .daemonUnavailable: return "无法连接 TUN 服务。请从「应用程序」启动新版微澜，并在「登录项与扩展」中开启微澜后台服务。"
        case .approvalRequired: return "请在「系统设置 → 通用 → 登录项与扩展」允许微澜的后台服务，然后重新连接 TUN。"
        case .ownerBusy: return "TUN 服务正由另一个宿主会话占用。"
        case .notRunning: return "TUN 会话未在运行。"
        case .unsupported: return "当前平台不支持原生 TUN 守护服务。"
        }
    }
}

struct TunDaemonInspection: Codable, Equatable, Sendable {
    let running: Bool
    let isRoot: Bool
    let deviceName: String?
    let boundPort: Int?
    let protocolVersion: Int
    let tunActive: Bool

    init(
        running: Bool,
        isRoot: Bool,
        deviceName: String?,
        boundPort: Int?,
        protocolVersion: Int,
        tunActive: Bool? = nil
    ) {
        self.running = running
        self.isRoot = isRoot
        self.deviceName = deviceName
        self.boundPort = boundPort
        self.protocolVersion = protocolVersion
        self.tunActive = tunActive ?? running
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let running = try container.decode(Bool.self, forKey: .running)
        self.init(
            running: running,
            isRoot: try container.decode(Bool.self, forKey: .isRoot),
            deviceName: try container.decodeIfPresent(String.self, forKey: .deviceName),
            boundPort: try container.decodeIfPresent(Int.self, forKey: .boundPort),
            protocolVersion: try container.decode(Int.self, forKey: .protocolVersion),
            tunActive: try container.decodeIfPresent(Bool.self, forKey: .tunActive) ?? running
        )
    }
}

struct TunOperationReply: Codable, Equatable, Sendable {
    let result: Int
    let stage: String
    let deviceName: String?
    let boundPort: Int?
    let detail: String?

    init(
        result: TunDaemonResult,
        stage: String,
        deviceName: String? = nil,
        boundPort: Int? = nil,
        detail: String? = nil
    ) {
        self.result = result.rawValue
        self.stage = stage
        self.deviceName = deviceName
        self.boundPort = boundPort
        self.detail = detail
    }

    var daemonResult: TunDaemonResult {
        TunDaemonResult(rawValue: result) ?? .startFailed
    }
}
#endif
