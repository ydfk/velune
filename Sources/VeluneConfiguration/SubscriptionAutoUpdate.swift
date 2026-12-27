import Foundation

/// 订阅自动更新触发机制，默认对齐 Clash Mi：打开应用及连接后检查。
public enum SubscriptionUpdateTrigger: String, Codable, CaseIterable, Sendable {
    case onAppActiveAndConnect = "appAndConnect"
    case onlyWhenConnected = "onlyConnected"
    case manualOnly = "manual"

    public var title: String {
        switch self {
        case .onAppActiveAndConnect: return "打开应用及连接后检查"
        case .onlyWhenConnected: return "仅在已连接后检查"
        case .manualOnly: return "仅手动更新"
        }
    }
}

/// 单份订阅的自动更新策略（默认每 24 小时、优先采用服务端下发的 profile-update-interval 响应头）。
public struct SubscriptionUpdatePolicy: Codable, Equatable, Sendable {
    public static let minimumMinutes = 5
    public static let maximumMinutes = 365 * 24 * 60
    public static let defaultMinutes = 24 * 60
    public static let failureCooldownSeconds: TimeInterval = 30 * 60

    public var enabled: Bool
    public var intervalMinutes: Int
    public var preferServerInterval: Bool
    public var serverIntervalHours: Int?
    public var trigger: SubscriptionUpdateTrigger
    public var lastFailedAt: Date?
    public var lastCheckedAt: Date?
    /// 脱敏后的最近自动检查结果代码：仅限 "updated" / "notModified" / "failed"。
    public var lastOutcome: String?

    public init(
        enabled: Bool = true,
        intervalMinutes: Int = Self.defaultMinutes,
        preferServerInterval: Bool = true,
        serverIntervalHours: Int? = nil,
        trigger: SubscriptionUpdateTrigger = .onAppActiveAndConnect,
        lastFailedAt: Date? = nil,
        lastCheckedAt: Date? = nil,
        lastOutcome: String? = nil
    ) {
        self.enabled = enabled
        self.intervalMinutes = min(max(intervalMinutes, Self.minimumMinutes), Self.maximumMinutes)
        self.preferServerInterval = preferServerInterval
        self.serverIntervalHours = serverIntervalHours.map { min(max($0, 1), 8760) }
        self.trigger = trigger
        self.lastFailedAt = lastFailedAt
        self.lastCheckedAt = lastCheckedAt
        self.lastOutcome = lastOutcome
    }

    public var clampedIntervalMinutes: Int {
        min(max(intervalMinutes, Self.minimumMinutes), Self.maximumMinutes)
    }

    public var effectiveIntervalSeconds: TimeInterval {
        if preferServerInterval, let serverHours = serverIntervalHours, serverHours >= 1 {
            let clamped = min(serverHours, 8760)
            return Double(clamped * 3600)
        }
        return Double(clampedIntervalMinutes * 60)
    }

    public func isDue(lastUpdatedAt: Date, now: Date = Date(), isConnected: Bool) -> Bool {
        guard enabled, trigger != .manualOnly else { return false }
        if trigger == .onlyWhenConnected, !isConnected { return false }
        let interval = effectiveIntervalSeconds
        guard now.timeIntervalSince(lastUpdatedAt) >= interval else { return false }
        if let lastFailedAt {
            let cooldown = min(interval, Self.failureCooldownSeconds)
            if now.timeIntervalSince(lastFailedAt) < cooldown { return false }
        }
        return true
    }

    public func nextUpdateDate(lastUpdatedAt: Date) -> Date? {
        guard enabled, trigger != .manualOnly else { return nil }
        return lastUpdatedAt.addingTimeInterval(effectiveIntervalSeconds)
    }

    /// 用户手动指定更新周期时同步关闭服务端周期优先，避免响应头静默覆盖用户选择。
    public func applyingManualInterval(_ minutes: Int) -> SubscriptionUpdatePolicy {
        var copy = self
        copy.intervalMinutes = min(max(minutes, Self.minimumMinutes), Self.maximumMinutes)
        copy.preferServerInterval = false
        return copy
    }

    public var effectiveIntervalDescription: String {
        if preferServerInterval, let serverHours = serverIntervalHours, serverHours >= 1 {
            return "遵循订阅返回周期：每 \(min(serverHours, 8760)) 小时"
        }
        let minutes = clampedIntervalMinutes
        if let preset = Self.presetIntervals.first(where: { $0.minutes == minutes }) {
            return preset.title
        }
        return "每 \(minutes) 分钟"
    }

    public var lastOutcomeTitle: String? {
        switch lastOutcome {
        case "updated": return "已更新"
        case "notModified": return "无变更"
        case "failed": return "检查失败，稍后重试"
        default: return nil
        }
    }

    public static let presetIntervals: [(minutes: Int, title: String)] = [
        (60, "每 1 小时"),
        (360, "每 6 小时"),
        (720, "每 12 小时"),
        (1440, "每 24 小时"),
        (4320, "每 3 天"),
        (10080, "每 7 天")
    ]
}

/// 独立保存订阅自动更新策略（仅含周期与触发状态，绝不包含订阅 URL 或凭据）。
public actor SubscriptionUpdateScheduleStore {
    private struct FilePayload: Codable {
        let schemaVersion: Int
        var policies: [String: SubscriptionUpdatePolicy]
    }

    private let fileURL: URL
    private var cache: [UUID: SubscriptionUpdatePolicy]?

    public init(root: URL) {
        self.fileURL = root.appendingPathComponent("subscription-schedules.json")
    }

    public func policy(for id: UUID) -> SubscriptionUpdatePolicy {
        let map = loadIfNeeded()
        return map[id] ?? SubscriptionUpdatePolicy()
    }

    public func allPolicies() -> [UUID: SubscriptionUpdatePolicy] {
        loadIfNeeded()
    }

    public func setPolicy(_ policy: SubscriptionUpdatePolicy, for id: UUID) throws {
        var map = loadIfNeeded()
        var normalized = policy
        normalized.intervalMinutes = min(max(policy.intervalMinutes, SubscriptionUpdatePolicy.minimumMinutes), SubscriptionUpdatePolicy.maximumMinutes)
        normalized.serverIntervalHours = policy.serverIntervalHours.map { min(max($0, 1), 8760) }
        map[id] = normalized
        try persist(map)
    }

    public func recordServerInterval(_ hours: Int?, for id: UUID) throws {
        guard let hours else { return }
        var current = policy(for: id)
        let clamped = min(max(hours, 1), 8760)
        guard current.serverIntervalHours != clamped else { return }
        current.serverIntervalHours = clamped
        try setPolicy(current, for: id)
    }

    public func recordFailure(at date: Date = Date(), for id: UUID) throws {
        var current = policy(for: id)
        current.lastFailedAt = date
        try setPolicy(current, for: id)
    }

    public func clearFailure(for id: UUID) throws {
        var map = loadIfNeeded()
        guard var current = map[id], current.lastFailedAt != nil else { return }
        current.lastFailedAt = nil
        map[id] = current
        try persist(map)
    }

    /// 记录一次脱敏的自动检查时间与结果代码；失败写入冷却时间，成功或无变更清空冷却。
    public func recordCheckOutcome(_ outcome: String, at date: Date = Date(), for id: UUID) throws {
        let normalizedOutcome: String
        switch outcome {
        case "updated", "notModified", "failed":
            normalizedOutcome = outcome
        default:
            return
        }
        var current = policy(for: id)
        current.lastCheckedAt = date
        current.lastOutcome = normalizedOutcome
        if normalizedOutcome == "failed" {
            current.lastFailedAt = date
        } else {
            current.lastFailedAt = nil
        }
        try setPolicy(current, for: id)
    }

    public func prune(validProfileIDs: Set<UUID>) throws {
        var map = loadIfNeeded()
        let before = map.count
        map = map.filter { validProfileIDs.contains($0.key) }
        if map.count != before {
            try persist(map)
        }
    }

    private func loadIfNeeded() -> [UUID: SubscriptionUpdatePolicy] {
        if let cache { return cache }
        guard FileManager.default.fileExists(atPath: fileURL.path),
              let data = try? Data(contentsOf: fileURL),
              let payload = try? JSONDecoder().decode(FilePayload.self, from: data),
              payload.schemaVersion == 1 else {
            cache = [:]
            return [:]
        }
        var decoded: [UUID: SubscriptionUpdatePolicy] = [:]
        for (key, value) in payload.policies {
            if let id = UUID(uuidString: key) {
                decoded[id] = value
            }
        }
        cache = decoded
        return decoded
    }

    private func persist(_ map: [UUID: SubscriptionUpdatePolicy]) throws {
        let directory = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var raw: [String: SubscriptionUpdatePolicy] = [:]
        for (id, policy) in map { raw[id.uuidString] = policy }
        let encoded = try JSONEncoder().encode(FilePayload(schemaVersion: 1, policies: raw))
        #if os(iOS) || os(tvOS)
        try encoded.write(to: fileURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        #else
        try encoded.write(to: fileURL, options: .atomic)
        #endif
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
        cache = map
    }
}
