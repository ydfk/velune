#if DEBUG && targetEnvironment(simulator)
import Foundation

// 仅显式隔离 UI 测试使用；页面会标注合成记录，不冒充真实网络或系统隧道。
@MainActor final class SyntheticConnections {
    private var items: [CoreConnection] = (0..<40).map { makeItem($0) }
    private static func makeItem(_ index: Int) -> CoreConnection {
        let destination: String
        if index == 0 { destination = "echo.velune.test:443" }
        else if index == 1 { destination = "[2001:db8:1234:5678:90ab:cdef:1234:5678]:443" }
        else { destination = "stream-\(index).velune.test:443" }
        let upload = Int64(index + 1) * 1024
        let download = Int64(index + 1) * 4096
        return CoreConnection(id: String(format: "%08x-0000-4000-8000-000000000001", index + 1), network: index == 1 ? "udp" : "tcp",
            source: "198.18.0.10:\(40000 + index)", destination: destination,
            rule: "DomainSuffix", rulePayload: "velune.test", chains: ["A", "Choice"],
            startedAtMilliseconds: 1_796_976_000_000, upload: upload, download: download)
    }
    private let upload = Int64(40 * 41 / 2) * 1024
    private let download = Int64(40 * 41 / 2) * 4096
    func reply(_ request: CoreControlRequest) -> CoreControlReply? {
        switch request.command {
        case .connections:
            if ProcessInfo.processInfo.environment["VELUNE_UI_TEST_CONNECTION_FAILURE"] == "1" { return CoreControlReply(error: .operationFailed) }
            let query = (request.query ?? "").lowercased()
            let filtered = items.filter { query.isEmpty || ($0.destination + " " + $0.source + " " + $0.rule + " " + $0.rulePayload + " " + $0.chains.joined(separator: " ")).lowercased().contains(query) }
            let after = filtered.filter { $0.id > (request.connectionCursor ?? "") }
            let page = Array(after.prefix(request.limit ?? 16))
            return CoreControlReply(connections: CoreConnectionPage(items: page, total: filtered.count, activeTotal: items.count,
                nextCursor: page.count < after.count ? page.last?.id : nil,
                upload: upload, download: download))
        case .closeConnection:
            guard let id = request.connectionID, items.contains(where: { $0.id == id }) else { return CoreControlReply(error: .notFound) }
            items.removeAll { $0.id == id }; return CoreControlReply(closedConnectionID: id)
        default: return nil
        }
    }
}
#endif
