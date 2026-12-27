import Foundation

public enum DiagnosticMode: String, Codable, Sendable { case system, localCore, synthetic }
public struct DiagnosticHostState: Codable, Equatable, Sendable {
    public let phase: String
    public let systemStatus: String
    public let failure: String?
    public let mode: DiagnosticMode
    public init(phase: ConnectionPhase, systemStatus: SystemTunnelStatus, failure: TunnelControlError?, mode: DiagnosticMode) {
        self.phase = phase.rawValue; self.systemStatus = systemStatus.rawValue; self.mode = mode
        self.failure = failure.map { error in
            switch error {
            case .busy: "busy"; case .unsupportedEnvironment: "unsupportedEnvironment"; case .providerUnreachable: "providerUnreachable"
            case .providerMismatch: "providerMismatch"; case .preferencesUnavailable: "preferencesUnavailable"; case .startFailed: "startFailed"
            case .preparationFailed: "preparationFailed"; case .extensionApprovalRequired: "extensionApprovalRequired"
            }
        }
    }
    public var phaseTitle: String {
        switch ConnectionPhase(rawValue: phase) {
        case .unconfigured: "尚未设置"; case .disconnected: "未连接"; case .preparing: "正在准备配置"
        case .starting, .connecting: "正在连接"; case .verifying: "正在确认"; case .connected: "隧道已连接"
        case .reasserting: "正在恢复"; case .disconnecting: "正在断开"; case .unavailable: "此环境不支持隧道"
        case .failed: "连接未完成"; case nil: "状态未知"
        }
    }
    public var systemStatusTitle: String {
        switch SystemTunnelStatus(rawValue: systemStatus) {
        case .invalid: "尚无有效配置"; case .disconnected: "未连接"; case .connecting: "正在连接"
        case .connected: "系统已连接"; case .reasserting: "正在恢复"; case .disconnecting: "正在断开"; case nil: "状态未知"
        }
    }
    var isValid: Bool {
        ConnectionPhase(rawValue: phase) != nil && SystemTunnelStatus(rawValue: systemStatus) != nil &&
            (failure.map { ["busy", "unsupportedEnvironment", "providerUnreachable", "providerMismatch", "preferencesUnavailable", "startFailed", "preparationFailed", "extensionApprovalRequired"].contains($0) } ?? true)
    }
}
public struct DiagnosticEnvironment: Codable, Equatable, Sendable {
    public enum Platform: String, Codable, Sendable { case iOS, macOS }
    public let platform: Platform
    public let osMajor: Int
    public let osMinor: Int
    public let osPatch: Int
    public let appVersion: String?
    public let buildVersion: String?
    public init(platform: Platform, os: OperatingSystemVersion, appVersion: String?, buildVersion: String?) {
        self.platform = platform; osMajor = os.majorVersion; osMinor = os.minorVersion; osPatch = os.patchVersion
        self.appVersion = appVersion.flatMap { Self.validVersion($0) ? $0 : nil }
        self.buildVersion = buildVersion.flatMap { Self.validVersion($0) ? $0 : nil }
    }
    static func validVersion(_ value: String) -> Bool {
        value.utf8.count <= 19 && value.utf8.allSatisfy({ (48...57).contains($0) || $0 == 46 }) && value.range(of: "^[0-9]{1,4}(\\.[0-9]{1,4}){0,3}$", options: .regularExpression) != nil
    }
    var isValid: Bool {
        [osMajor, osMinor, osPatch].allSatisfy { (0...999).contains($0) } &&
            appVersion.map(Self.validVersion) != false && buildVersion.map(Self.validVersion) != false
    }
}
public struct DiagnosticLogCoverage: Codable, Equatable, Sendable {
    public let recordedAtMilliseconds: Int64
    public let currentSource: Bool
    public let loadedOnly: Bool
    public let matchingAtLastRead: Int
    public let retainedAtLastRead: Int
    public let evictedAtLastRead: Int64
    public let moreAvailable: Bool
    public let minimumLevel: CoreLogLevel
}
public enum DiagnosticLogAccess: String, Codable, Sendable { case notRead, current, stale, failed }
public struct DiagnosticReport: Codable, Equatable, Sendable {
    public static let maximumBytes = 128 * 1024
    public let schemaVersion: Int
    public let generatedAtMilliseconds: Int64
    public let environment: DiagnosticEnvironment
    public let host: DiagnosticHostState
    public let coreVersion: String
    public let controlProtocol: Int
    public let coverage: DiagnosticLogCoverage?
    public let logAccess: DiagnosticLogAccess
    public let entries: [CoreLogEntry]
    public let recentAttempt: ConnectionAttemptRecord?
    public let tunnelMemoryFootprintBytes: UInt64?
    public let lifecycleTimeline: [String]?
    public init(environment: DiagnosticEnvironment, host: DiagnosticHostState, snapshot: LogReadSnapshot?, current: ProviderReport?, logReadFailed: Bool = false, recentAttempt: ConnectionAttemptRecord? = nil, lifecycleTimeline: [String]? = nil, now: Date = Date()) {
        schemaVersion = 1; generatedAtMilliseconds = Int64(now.timeIntervalSince1970 * 1000)
        self.environment = environment; self.host = host; coreVersion = "1.19.34"; controlProtocol = 1
        self.recentAttempt = recentAttempt
        self.tunnelMemoryFootprintBytes = current?.memoryFootprintBytes
        self.lifecycleTimeline = lifecycleTimeline.flatMap { items in
            let trimmed = Array(items.suffix(TunnelLifecycleJournal.maxEntries)).map { $0.utf8.count <= 240 ? $0 : String($0.prefix(236)) }
            return trimmed.isEmpty ? nil : trimmed
        }
        logAccess = logReadFailed ? .failed : snapshot == nil ? .notRead : current?.isReady == true && current == snapshot?.source ? .current : .stale
        entries = snapshot?.entries ?? []
        coverage = snapshot.map {
            DiagnosticLogCoverage(recordedAtMilliseconds: Int64($0.readAt.timeIntervalSince1970 * 1000), currentSource: current?.isReady == true && current == $0.source,
                loadedOnly: true, matchingAtLastRead: $0.page.total, retainedAtLastRead: $0.page.retained, evictedAtLastRead: $0.page.evicted,
                moreAvailable: $0.page.nextBefore != nil, minimumLevel: $0.minimumLevel)
        }
    }
    public func clipboardSummary() -> String {
        var lines: [String] = []
        lines.append("微澜 Velune 诊断摘要（已脱敏）")
        lines.append("平台: \(environment.platform.rawValue) \(environment.osMajor).\(environment.osMinor).\(environment.osPatch)")
        lines.append("应用版本: \(environment.appVersion ?? "未提供") (\(environment.buildVersion ?? "—"))")
        lines.append("内核版本: \(coreVersion)")
        lines.append("状态: \(host.phase) / 系统: \(host.systemStatus)")
        if let failure = host.failure { lines.append("错误代码: \(failure)") }
        if environment.platform == .iOS, let bytes = tunnelMemoryFootprintBytes {
            let mib = Double(bytes) / 1_048_576.0
            lines.append(String(format: "扩展物理内存: %.1f MiB / 50.0 MiB", mib))
        }
        lines.append("已加载日志摘要: \(entries.count) 条 (\(logAccess.rawValue))")
        if let recentAttempt {
            lines.append("")
            lines.append(recentAttempt.sanitizedSummaryText())
        }
        if let lifecycleTimeline, !lifecycleTimeline.isEmpty {
            lines.append("")
            lines.append("=== 扩展生命周期黑匣子（最近 \(lifecycleTimeline.count) 条）===")
            lines.append(contentsOf: lifecycleTimeline)
        }
        return lines.joined(separator: "\n")
    }
    public func validate() throws {
        guard schemaVersion == 1, controlProtocol == 1, DiagnosticEnvironment.validVersion(coreVersion), environment.isValid, host.isValid,
              generatedAtMilliseconds >= 0, generatedAtMilliseconds <= Int64(Date.distantFuture.timeIntervalSince1970 * 1000),
              entries.count <= CoreLogPage.maximumRecords, entries.allSatisfy(\.isValid), Set(entries.map(\.sequence)).count == entries.count,
              entries.map(\.sequence) == entries.map(\.sequence).sorted(by: >) else { throw TunnelMessageError.invalidMessage }
        if let lifecycleTimeline {
            guard lifecycleTimeline.count <= TunnelLifecycleJournal.maxEntries,
                  lifecycleTimeline.allSatisfy({ $0.utf8.count <= 240 }) else { throw TunnelMessageError.invalidMessage }
        }
        if let coverage {
            guard coverage.loadedOnly, coverage.recordedAtMilliseconds >= 0, coverage.recordedAtMilliseconds <= Int64(Date.distantFuture.timeIntervalSince1970 * 1000),
                  entries.count <= coverage.matchingAtLastRead, (0...256).contains(coverage.retainedAtLastRead), (0...coverage.retainedAtLastRead).contains(coverage.matchingAtLastRead), coverage.evictedAtLastRead >= 0,
                  entries.allSatisfy({ $0.level.rank >= coverage.minimumLevel.rank }) else { throw TunnelMessageError.invalidMessage }
        } else if !entries.isEmpty { throw TunnelMessageError.invalidMessage }
    }
    public func encoded() throws -> Data {
        try validate()
        let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(self)
        guard data.count <= Self.maximumBytes else { throw TunnelMessageError.oversizedMessage }; return data
    }
    public static func decode(_ data: Data) throws -> Self {
        guard data.count <= maximumBytes else { throw TunnelMessageError.oversizedMessage }
        let report = try JSONDecoder().decode(Self.self, from: data); try report.validate(); return report
    }
}
