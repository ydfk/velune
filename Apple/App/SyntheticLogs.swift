#if DEBUG && targetEnvironment(simulator)
import Foundation

// 仅合法隔离根目录中显式启用；真实核心日志流程另行验证。
@MainActor final class SyntheticLogs {
    private var entries: [CoreLogEntry] = (1...40).map { index in
        CoreLogEntry(sequence: Int64(index), recordedAtMilliseconds: 1_796_976_000_000 + Int64(index) * 1000,
            level: index.isMultiple(of: 2) ? .warning : .info, kind: index.isMultiple(of: 3) ? .dns : .tcp,
            reason: index.isMultiple(of: 2) ? .timeout : .none)
    }
    private var level = CoreLogLevel.info
    private var cleared: Int64 = 0
    func reply(_ request: CoreControlRequest) -> CoreControlReply? {
        switch request.command {
        case .logs: return CoreControlReply(logs: page(request))
        case .setLogLevel:
            guard let value = request.logLevel else { return CoreControlReply(error: .invalidRequest) }
            level = value; return CoreControlReply(logSettings: CoreLogSettings(level: value))
        case .clearLogs:
            entries = []; cleared = 40; return CoreControlReply(logs: page(CoreControlRequest(.logs)))
        default: return nil
        }
    }
    private func page(_ request: CoreControlRequest) -> CoreLogPage {
        let filtered = entries.reversed().filter { $0.level.rank >= (request.logLevel ?? .info).rank }
        let eligible = filtered.filter { entry in request.logBefore.map { entry.sequence < $0 } ?? true }
        let items = Array(eligible.prefix(request.limit ?? 16))
        return CoreLogPage(streamID: "00000002-0000-4000-8000-000000000001", items: items, retained: entries.count, total: filtered.count,
            latestSequence: 40, nextBefore: eligible.count > items.count ? items.last?.sequence : nil, evicted: 0, clearedThrough: cleared, captureLevel: level)
    }
}
#endif
