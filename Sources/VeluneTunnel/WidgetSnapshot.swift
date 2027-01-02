import Foundation

/// 供 iOS 26 系统小组件与控制中心读取的脱敏运行状态快照，不含订阅地址、节点地址或凭据。
public struct VeluneWidgetSnapshot: Codable, Equatable, Sendable {
    public let schemaVersion: Int
    public let phase: String
    public let profileName: String?
    public let mode: String?
    public let primaryGroup: String?
    public let primaryNode: String?
    public let updatedAt: Date

    public init(
        phase: String,
        profileName: String? = nil,
        mode: String? = nil,
        primaryGroup: String? = nil,
        primaryNode: String? = nil,
        updatedAt: Date = Date()
    ) {
        self.schemaVersion = 1
        self.phase = phase
        self.profileName = profileName.map { String($0.prefix(64)) }
        self.mode = mode
        self.primaryGroup = primaryGroup.map { String($0.prefix(64)) }
        self.primaryNode = primaryNode.map { String($0.prefix(64)) }
        self.updatedAt = updatedAt
    }

    public var isConnected: Bool { phase == "connected" }
    public var isConnecting: Bool { phase == "connecting" }
    public var isDisconnecting: Bool { phase == "disconnecting" }
    public var showsDisconnectAction: Bool { phase == "connected" || phase == "connecting" }

    public var statusTitle: String {
        switch phase {
        case "connected": return "已连接"
        case "connecting": return "连接中"
        case "disconnecting": return "断开中"
        case "failed": return "连接失败"
        default: return "未连接"
        }
    }

    public var modeTitle: String {
        switch mode {
        case "global": return "全局"
        case "direct": return "直连"
        case "rule": return "规则"
        default: return "规则"
        }
    }

    public static let placeholder = VeluneWidgetSnapshot(
        phase: "disconnected",
        profileName: "微澜",
        mode: "rule",
        primaryGroup: nil,
        primaryNode: nil
    )
}

public enum VeluneWidgetStore {
    public static let filename = "widget-status.json"

    public static func fileURL(in container: URL) -> URL {
        container.appendingPathComponent(filename)
    }

    public static func load(in container: URL) -> VeluneWidgetSnapshot? {
        let url = fileURL(in: container)
        guard FileManager.default.fileExists(atPath: url.path),
              let data = try? Data(contentsOf: url),
              data.count <= 16384,
              let decoded = try? JSONDecoder().decode(VeluneWidgetSnapshot.self, from: data),
              decoded.schemaVersion == 1 else {
            return nil
        }
        return decoded
    }

    public static func save(_ snapshot: VeluneWidgetSnapshot, in container: URL) {
        guard let encoded = try? JSONEncoder().encode(snapshot), encoded.count <= 16384 else { return }
        let url = fileURL(in: container)
        try? FileManager.default.createDirectory(at: container, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        #if os(iOS) || os(tvOS)
        try? encoded.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        #else
        try? encoded.write(to: url, options: .atomic)
        #endif
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    public static func loadShared() -> VeluneWidgetSnapshot? {
        guard let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: TunnelIdentifiers.appGroup) else {
            return nil
        }
        return load(in: container)
    }

    public static func saveShared(_ snapshot: VeluneWidgetSnapshot) {
        guard let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: TunnelIdentifiers.appGroup) else {
            return
        }
        save(snapshot, in: container)
    }
}
