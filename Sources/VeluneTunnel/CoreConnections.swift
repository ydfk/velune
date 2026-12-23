import Foundation

public struct CoreConnection: Codable, Equatable, Identifiable, Sendable {
    public let id: String
    public let network: String
    public let source: String
    public let destination: String
    public let rule: String
    public let rulePayload: String
    public let chains: [String]
    public let startedAtMilliseconds: Int64
    public let upload: Int64
    public let download: Int64
    public let truncated: Bool

    public init(id: String, network: String, source: String, destination: String, rule: String, rulePayload: String,
                chains: [String], startedAtMilliseconds: Int64, upload: Int64, download: Int64, truncated: Bool = false) {
        self.id = id; self.network = network; self.source = source; self.destination = destination
        self.rule = rule; self.rulePayload = rulePayload; self.chains = chains
        self.startedAtMilliseconds = startedAtMilliseconds; self.upload = upload; self.download = download; self.truncated = truncated
    }
    static func validID(_ value: String) -> Bool { UUID(uuidString: value)?.uuidString.lowercased() == value }
    var isValid: Bool {
        Self.validID(id) && ["tcp", "udp", "all", "invalid"].contains(network) && upload >= 0 && download >= 0 && startedAtMilliseconds >= 0 &&
            chains.count <= 8 && ([source, destination, rule, rulePayload] + chains).allSatisfy {
                $0.utf8.count <= 256 && !$0.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
            }
    }
}
public struct CoreConnectionPage: Codable, Equatable, Sendable {
    public let items: [CoreConnection]
    public let total: Int
    public let activeTotal: Int
    public let nextCursor: String?
    public let upload: Int64
    public let download: Int64
    public let memoryBytes: UInt64?
    public init(items: [CoreConnection], total: Int, activeTotal: Int, nextCursor: String? = nil, upload: Int64, download: Int64, memoryBytes: UInt64? = nil) {
        self.items = items; self.total = total; self.activeTotal = activeTotal; self.nextCursor = nextCursor
        self.upload = upload; self.download = download; self.memoryBytes = memoryBytes
    }
    func validate(for request: CoreControlRequest) throws {
        let ids = items.map(\.id)
        guard total >= items.count, activeTotal >= total, upload >= 0, download >= 0,
              items.count <= (request.limit ?? 16), items.allSatisfy(\.isValid),
              Set(ids).count == ids.count, ids == ids.sorted(), ids.allSatisfy({ $0 > (request.connectionCursor ?? "") }),
              nextCursor == nil || (!items.isEmpty && nextCursor == ids.last) else { throw TunnelMessageError.invalidMessage }
        // 首屏必须说明是否还有结果，不能把漏掉的记录包装成空成功。
        if request.connectionCursor == nil {
            guard (nextCursor == nil ? items.count == total : items.count < total) else { throw TunnelMessageError.invalidMessage }
        }
    }
}
