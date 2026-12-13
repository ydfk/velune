import CryptoKit
import Foundation

// 仅供显式本机夹具验证使用；正式宿主不包含此源文件。
enum EncryptedDNSProbe {
    private enum Failure: String, Error {
        case fixture, runtime, packet, timeout, response
    }
    private struct Scenario: Decodable {
        let name: String
        let source: Data
    }
    private struct Fixture: Decodable {
        let schemaVersion: Int
        let runID: String
        let cases: [Scenario]
    }
    private struct Outcome: Encodable {
        let name: String
        let sourceSHA256: String
        let passed: Bool
        let failure: String?
    }
    private struct Report: Encodable {
        let schemaVersion = 1
        let scope = "apple-abi-local-encrypted-dns"
        let runID: String
        let passed: Bool
        let cases: [Outcome]
    }

    static func verify() throws {
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let input = documents.appendingPathComponent("encrypted-dns-fixture.json")
        let attributes = try input.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey])
        guard attributes.isRegularFile == true, attributes.isSymbolicLink != true,
              let size = attributes.fileSize, (1...65536).contains(size) else { throw Failure.fixture }
        let fixture = try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: input))
        guard fixture.schemaVersion == 1, fixture.runID.count == 32,
              fixture.runID.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
              fixture.cases.count == 4, Set(fixture.cases.map(\.name)) == ["dot", "doh-h2", "doh-h3", "doq"],
              fixture.cases.allSatisfy({ !$0.source.isEmpty && $0.source.count <= 4 * 1024 * 1024 }) else { throw Failure.fixture }
        var outcomes: [Outcome] = []
        let output = documents.appendingPathComponent("encrypted-dns-result.json")
        for (index, scenario) in fixture.cases.enumerated() {
            let hash = SHA256.hash(data: scenario.source).map { String(format: "%02x", $0) }.joined()
            do {
                try verify(scenario, index: index)
                outcomes.append(Outcome(name: scenario.name, sourceSHA256: hash, passed: true, failure: nil))
            } catch {
                outcomes.append(Outcome(name: scenario.name, sourceSHA256: hash, passed: false,
                                        failure: (error as? Failure)?.rawValue ?? Failure.runtime.rawValue))
                try write(Report(runID: fixture.runID, passed: false, cases: outcomes), to: output)
                throw error
            }
        }
        try write(Report(runID: fixture.runID, passed: true, cases: outcomes), to: output)
    }

    private static func write(_ report: Report, to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(report).write(to: url, options: .atomic)
    }

    private static func verify(_ scenario: Scenario, index: Int) throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("velune-encrypted-dns-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let runtime = try PacketRuntime(configuration: scenario.source, directory: directory, outboundInterface: "")
        defer { runtime.stop() }
        guard runtime.dnsReady else { throw Failure.runtime }
        let identifier = 0x4100 + index, port = 53000 + index
        let query = dnsQuery("apple-" + scenario.name + ".velune.test", identifier: identifier)
        guard try runtime.push(ipv4Packet(query, port: port)) else { throw Failure.packet }
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while ContinuousClock.now < deadline {
            guard let packet = try runtime.pull(), let payload = dnsPayload(packet, port: port) else { continue }
            guard correctAnswer(payload, query: query, identifier: identifier) else { throw Failure.response }
            return
        }
        throw Failure.timeout
    }

    private static func dnsQuery(_ name: String, identifier: Int) -> [UInt8] {
        var message = [UInt8](repeating: 0, count: 12)
        put(identifier, into: &message, at: 0)
        put(0x0100, into: &message, at: 2)
        put(1, into: &message, at: 4)
        for label in name.split(separator: ".") {
            let bytes = Array(label.utf8)
            message.append(UInt8(bytes.count)); message += bytes
        }
        message += [0, 0, 1, 0, 1]
        return message
    }

    private static func ipv4Packet(_ query: [UInt8], port: Int) -> Data {
        var packet = [UInt8](repeating: 0, count: 28)
        packet[0] = 0x45
        put(28 + query.count, into: &packet, at: 2)
        packet[8] = 64; packet[9] = 17
        packet.replaceSubrange(12..<20, with: [198, 18, 0, 10, 198, 18, 0, 2])
        put(checksum(Array(packet.prefix(20))), into: &packet, at: 10)
        put(port, into: &packet, at: 20); put(53, into: &packet, at: 22)
        put(8 + query.count, into: &packet, at: 24)
        // IPv4 UDP 允许零校验和，IP 头仍计算真实校验和。
        packet += query
        return Data(packet)
    }

    private static func dnsPayload(_ packet: Data, port: Int) -> [UInt8]? {
        let bytes = Array(packet)
        guard bytes.count >= 28, bytes[0] >> 4 == 4, bytes[9] == 17 else { return nil }
        let header = Int(bytes[0] & 15) * 4
        guard header >= 20, header + 8 <= bytes.count,
              Array(bytes[12..<20]) == [198, 18, 0, 2, 198, 18, 0, 10],
              word(bytes, at: header) == 53, word(bytes, at: header + 2) == port else { return nil }
        let length = word(bytes, at: header + 4)
        guard length >= 8, header + length <= bytes.count else { return nil }
        return Array(bytes[(header + 8)..<(header + length)])
    }

    private static func correctAnswer(_ answer: [UInt8], query: [UInt8], identifier: Int) -> Bool {
        guard answer.count >= query.count + 16, word(answer, at: 0) == identifier,
              word(answer, at: 2) & 0x800f == 0x8000,
              word(answer, at: 4) == 1, word(answer, at: 6) == 1,
              word(answer, at: 8) == 0, word(answer, at: 10) == 0,
              Array(answer[12..<query.count]) == Array(query[12...]),
              let record = skipName(answer, at: query.count),
              record + 14 <= answer.count,
              word(answer, at: record) == 1, word(answer, at: record + 2) == 1,
              word(answer, at: record + 8) == 4,
              Array(answer[(record + 10)..<(record + 14)]) == [203, 0, 113, 77] else { return false }
        return record + 14 == answer.count
    }

    private static func skipName(_ bytes: [UInt8], at start: Int) -> Int? {
        var offset = start
        for _ in 0..<128 {
            guard offset < bytes.count else { return nil }
            let size = Int(bytes[offset]); offset += 1
            if size == 0 { return offset }
            if size & 0xc0 == 0xc0 { return offset < bytes.count ? offset + 1 : nil }
            guard size <= 63, offset + size <= bytes.count else { return nil }
            offset += size
        }
        return nil
    }
    private static func word(_ bytes: [UInt8], at offset: Int) -> Int {
        Int(bytes[offset]) << 8 | Int(bytes[offset + 1])
    }
    private static func put(_ value: Int, into bytes: inout [UInt8], at offset: Int) {
        bytes[offset] = UInt8(truncatingIfNeeded: value >> 8)
        bytes[offset + 1] = UInt8(truncatingIfNeeded: value)
    }
    private static func checksum(_ bytes: [UInt8]) -> Int {
        var sum = 0
        for index in stride(from: 0, to: bytes.count, by: 2) { sum += word(bytes, at: index) }
        while sum >> 16 > 0 { sum = (sum & 0xffff) + (sum >> 16) }
        return ~sum & 0xffff
    }
}
