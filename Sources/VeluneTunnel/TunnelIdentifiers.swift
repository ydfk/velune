import Darwin
import Foundation

public enum TunnelIdentifiers {
    public static let providerBundleID = "dev.velune.tunnel"
    public static let appGroup = "group.dev.velune.shared"

    #if os(macOS)
    /// 获取 macOS 运行时共享目录；Developer ID 独立分发包不含 App Group 权限时自动回退至 Application Support。
    public static func macRuntimeContainerURL(fileManager: FileManager = .default) -> URL? {
        if let container = fileManager.containerURL(forSecurityApplicationGroupIdentifier: appGroup) {
            return container
        }
        guard let support = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            return nil
        }
        let fallback = support.appendingPathComponent("Velune/shared", isDirectory: true)
        do {
            try fileManager.createDirectory(at: fallback, withIntermediateDirectories: true)
            return fallback
        } catch {
            return nil
        }
    }
    #endif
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

/// 持久化在 App Group 中的脱敏生命周期与内存事件，用于排查后台被杀、重启原因与内存曲线。
public struct TunnelLifecycleEvent: Codable, Equatable, Sendable {
    public let tsMs: Int64
    public let pid: Int32
    public let source: String
    public let event: String
    public let detail: String?
    public let physBytes: UInt64?
    public let goAllocBytes: UInt64?
    public let goInuseBytes: UInt64?
    public let goUnreleasedBytes: UInt64?
    public let goroutines: Int32?
    public let activeConnections: Int32?
    public let uptimeSec: Int64?
    public let writeFailures: Int64?
    public let pushDrops: Int64?

    public init(
        tsMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000),
        pid: Int32 = getpid(),
        source: String,
        event: String,
        detail: String? = nil,
        physBytes: UInt64? = nil,
        goAllocBytes: UInt64? = nil,
        goInuseBytes: UInt64? = nil,
        goUnreleasedBytes: UInt64? = nil,
        goroutines: Int32? = nil,
        activeConnections: Int32? = nil,
        uptimeSec: Int64? = nil,
        writeFailures: Int64? = nil,
        pushDrops: Int64? = nil
    ) {
        self.tsMs = tsMs
        self.pid = pid
        self.source = StageTiming.sanitizeIdentifier(source, limit: 16) ?? "unknown"
        self.event = StageTiming.sanitizeIdentifier(event, limit: 40) ?? "unknown"
        self.detail = Self.sanitizeDetail(detail)
        self.physBytes = physBytes
        self.goAllocBytes = goAllocBytes
        self.goInuseBytes = goInuseBytes
        self.goUnreleasedBytes = goUnreleasedBytes
        self.goroutines = goroutines
        self.activeConnections = activeConnections
        self.uptimeSec = uptimeSec
        self.writeFailures = writeFailures
        self.pushDrops = pushDrops
    }

    private static func sanitizeDetail(_ value: String?) -> String? {
        guard let value, !value.isEmpty else { return nil }
        let allowed = value.unicodeScalars.filter { scalar in
            let code = scalar.value
            return (48...57).contains(code) || (65...90).contains(code) || (97...122).contains(code)
                || code == 45 || code == 95 || code == 46 || code == 61 || code == 44
                || code == 40 || code == 41 || code == 47 || code == 58 || code == 32
        }
        let result = String(String.UnicodeScalarView(allowed)).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !result.isEmpty else { return nil }
        return String(result.prefix(128))
    }

    public func formattedLine() -> String {
        let date = Date(timeIntervalSince1970: Double(tsMs) / 1000.0)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .autoupdatingCurrent
        let comps = calendar.dateComponents([.hour, .minute, .second], from: date)
        let ms = Int((tsMs % 1000 + 1000) % 1000)
        let clock = String(format: "%02d:%02d:%02d.%03d", comps.hour ?? 0, comps.minute ?? 0, comps.second ?? 0, ms)
        var parts = ["\(clock) [\(source) pid=\(pid)] \(event)"]
        if let uptimeSec { parts.append("up=\(uptimeSec)s") }
        if let physBytes { parts.append(String(format: "phys=%.1fM", Double(physBytes) / 1_048_576.0)) }
        if goAllocBytes != nil || goInuseBytes != nil || goUnreleasedBytes != nil {
            let a = Double(goAllocBytes ?? 0) / 1_048_576.0
            let i = Double(goInuseBytes ?? 0) / 1_048_576.0
            let u = Double(goUnreleasedBytes ?? 0) / 1_048_576.0
            parts.append(String(format: "go=%.1f/%.1f/%.1fM", a, i, u))
        }
        if let goroutines { parts.append("gr=\(goroutines)") }
        if let activeConnections { parts.append("conn=\(activeConnections)") }
        if let writeFailures, writeFailures > 0 { parts.append("wFail=\(writeFailures)") }
        if let pushDrops, pushDrops > 0 { parts.append("drop=\(pushDrops)") }
        if let detail, !detail.isEmpty { parts.append(detail) }
        let line = parts.joined(separator: " ")
        return line.utf8.count <= 240 ? line : String(line.prefix(236))
    }
}

/// 跨进程安全（flock + 原子写入）的循环黑匣子日志文件；所有读写失败静默降级，绝不阻塞隧道。
public enum TunnelLifecycleJournal {
    public static let maxEntries = 120
    public static let maxFileBytes = 40 * 1024

    private static func logURL(in container: URL) -> URL {
        container.appendingPathComponent("tunnel-lifecycle.jsonl")
    }

    private static func lockURL(in container: URL) -> URL {
        container.appendingPathComponent("tunnel-lifecycle.lock")
    }

    private static func withFileLock<T>(in container: URL, body: () -> T) -> T? {
        try? FileManager.default.createDirectory(at: container, withIntermediateDirectories: true)
        let path = lockURL(in: container).path
        let fd = open(path, O_CREAT | O_RDWR, 0o600)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        guard flock(fd, LOCK_EX) == 0 else { return nil }
        defer { flock(fd, LOCK_UN) }
        return body()
    }

    public static func append(_ event: TunnelLifecycleEvent, in container: URL) {
        let encoder = JSONEncoder()
        guard let encoded = try? encoder.encode(event),
              var line = String(data: encoded, encoding: .utf8), !line.contains("\n") else { return }
        line.append("\n")
        _ = withFileLock(in: container) {
            let url = logURL(in: container)
            var lines: [String] = []
            if let existing = try? Data(contentsOf: url), existing.count <= maxFileBytes * 2,
               let text = String(data: existing, encoding: .utf8) {
                lines = text.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
            }
            lines.append(line.trimmingCharacters(in: .newlines))
            if lines.count > maxEntries {
                lines = Array(lines.suffix(maxEntries))
            }
            var payload = Data((lines.joined(separator: "\n") + "\n").utf8)
            while payload.count > maxFileBytes && lines.count > 1 {
                lines.removeFirst()
                payload = Data((lines.joined(separator: "\n") + "\n").utf8)
            }
            try? payload.write(to: url, options: .atomic)
        }
    }

    public static func read(in container: URL, limit: Int = maxEntries) -> [TunnelLifecycleEvent] {
        let clamped = min(max(limit, 1), maxEntries)
        return withFileLock(in: container) { () -> [TunnelLifecycleEvent] in
            let url = logURL(in: container)
            guard let data = try? Data(contentsOf: url), data.count <= maxFileBytes * 2,
                  let text = String(data: data, encoding: .utf8) else { return [] }
            let decoder = JSONDecoder()
            let events = text.split(separator: "\n", omittingEmptySubsequences: true).compactMap { raw -> TunnelLifecycleEvent? in
                guard let lineData = raw.data(using: .utf8) else { return nil }
                return try? decoder.decode(TunnelLifecycleEvent.self, from: lineData)
            }
            return events.count > clamped ? Array(events.suffix(clamped)) : events
        } ?? []
    }

    public static func clear(in container: URL) {
        _ = withFileLock(in: container) {
            try? FileManager.default.removeItem(at: logURL(in: container))
        }
    }

    public static func formatSummaryLines(in container: URL, limit: Int = maxEntries) -> [String] {
        read(in: container, limit: limit).map { $0.formattedLine() }
    }

    public static func formatSummary(in container: URL, limit: Int = maxEntries) -> String {
        let lines = formatSummaryLines(in: container, limit: limit)
        guard !lines.isEmpty else { return "暂无扩展生命周期黑匣子记录。" }
        return (["=== 扩展生命周期黑匣子（最近 \(lines.count) 条）==="] + lines).joined(separator: "\n")
    }
}
