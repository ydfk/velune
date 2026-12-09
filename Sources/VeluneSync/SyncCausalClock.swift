import Foundation

public enum SyncClockError: Error { case invalidClock, limitReached }
public enum SyncClockRelation: Equatable, Sendable { case equal, precedes, succeeds, concurrent }

// 分量按空间内的随机副本标识计数，不读取设备时间或硬件标识。
public struct SyncCausalClock: Codable, Equatable, Sendable {
    public static let maximumReplicas = 128
    public static let maximumEncodedBytes = 16 * 1024
    public private(set) var components: [String: UInt64]
    public init() { components = [:] }
    public init(components: [String: UInt64]) throws {
        self.components = components
        guard isValid else { throw SyncClockError.invalidClock }
    }
    public var isEmpty: Bool { components.isEmpty }
    public var isValid: Bool {
        components.count <= Self.maximumReplicas && components.allSatisfy { id, counter in
            counter > 0 && id.utf8.count == 36 && UUID(uuidString: id)?.uuidString.lowercased() == id
        }
    }
    public func incrementing(replicaID: UUID) throws -> Self {
        var next = components
        let id = replicaID.uuidString.lowercased(), current = next[id] ?? 0
        guard current < UInt64.max, next[id] != nil || next.count < Self.maximumReplicas else { throw SyncClockError.limitReached }
        next[id] = current + 1
        return try Self(components: next)
    }
    public func merging(_ other: Self) throws -> Self {
        guard isValid, other.isValid else { throw SyncClockError.invalidClock }
        var next = components
        for (id, counter) in other.components { next[id] = max(next[id] ?? 0, counter) }
        guard next.count <= Self.maximumReplicas else { throw SyncClockError.limitReached }
        return try Self(components: next)
    }
    public func relation(to other: Self) -> SyncClockRelation {
        var less = false, greater = false
        for id in Set(components.keys).union(other.components.keys) {
            let lhs = components[id] ?? 0, rhs = other.components[id] ?? 0
            less = less || lhs < rhs; greater = greater || lhs > rhs
        }
        if less && greater { return .concurrent }
        if less { return .precedes }
        if greater { return .succeeds }
        return .equal
    }
    public func encoded() throws -> Data {
        guard isValid else { throw SyncClockError.invalidClock }
        let encoder = JSONEncoder(); encoder.outputFormatting = .sortedKeys
        let data = try encoder.encode(self)
        guard data.count <= Self.maximumEncodedBytes else { throw SyncClockError.limitReached }
        return data
    }
    public static func decode(_ data: Data) throws -> Self {
        guard data.count <= maximumEncodedBytes else { throw SyncClockError.limitReached }
        let clock = try JSONDecoder().decode(Self.self, from: data)
        guard clock.isValid else { throw SyncClockError.invalidClock }
        return clock
    }
    var authenticationBytes: Data {
        Data(components.keys.sorted().map { "\($0)=\(components[$0]!);" }.joined().utf8)
    }
}
