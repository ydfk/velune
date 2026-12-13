import CryptoKit
import Foundation

public struct NodeURIConversionError: Error, Equatable, Sendable {
    public enum Reason: String, Decodable, Sendable {
        case empty, exceedsLimit, invalidEncoding, invalidURI, unsupportedScheme, invalidPort
        case invalidParameters, unsupportedParameters, invalidCredentials, conversionFailed, coreRejected, busy, unavailable, invalidDirectory
    }
    public let reason: Reason
    public let line: Int
    public init(_ reason: Reason, line: Int = 0) { self.reason = reason; self.line = line }
    public var message: String {
        let detail: String
        switch reason {
        case .empty: detail = "请粘贴一条或多条节点链接。"
        case .exceedsLimit: detail = "内容超过当前限制：最多 1 MiB、256 条，每条最多 16 KiB。"
        case .invalidEncoding: detail = "无法读取链接编码，请使用原始节点链接或有效的 Base64 列表。"
        case .unsupportedScheme: detail = "当前节点链接支持 SS、VLESS、Trojan、VMess、Hysteria2、TUIC v5 和 AnyTLS。其他格式请先使用 YAML 配置。"
        case .unsupportedParameters: detail = "这条链接包含尚未支持的参数或传输方式，请使用 YAML 配置。"
        case .invalidPort: detail = "节点端口无效，请检查链接。"
        case .invalidCredentials: detail = "节点凭据无法通过检查，请检查完整链接。"
        case .invalidParameters: detail = "节点参数不完整、重复或无效，请检查链接。"
        case .invalidURI, .conversionFailed: detail = "无法解析完整节点链接，请检查来源内容。"
        case .coreRejected: detail = "生成的配置未通过内核检查，请检查节点参数或使用 YAML 配置。"
        case .busy: detail = "内核正在处理其他操作，请稍后重试。"
        case .unavailable, .invalidDirectory: detail = "暂时无法转换节点链接，请重试。"
        }
        return line > 0 ? "第 \(line) 条输入行：\(detail)" : detail
    }
}

public struct ConvertedNodeProfile: Equatable, Sendable {
    public struct Node: Decodable, Equatable, Sendable {
        public let name: String
        public let type: String
        public let skipsCertificateVerification: Bool
        public init(name: String, type: String, skipsCertificateVerification: Bool = false) {
            self.name = name; self.type = type; self.skipsCertificateVerification = skipsCertificateVerification
        }
    }
    public static let maximumInputBytes = 1024 * 1024
    public static let maximumResultBytes = 4 * 1024 * 1024
    public static let maximumCount = 256
    public let sourceSHA256: String
    public let yaml: Data
    public let nodes: [Node]

    public init(source: Data, yaml: Data, nodes: [Node]) throws {
        guard !source.isEmpty, source.count <= Self.maximumInputBytes else { throw NodeURIConversionError(.unavailable) }
        sourceSHA256 = Self.digest(source); self.yaml = yaml; self.nodes = nodes
        try validate(source: source)
    }
    public func validate(source: Data) throws {
        guard !source.isEmpty, source.count <= Self.maximumInputBytes, String(data: source, encoding: .utf8) != nil,
              sourceSHA256 == Self.digest(source), !yaml.isEmpty, yaml.count <= Self.maximumResultBytes,
              String(data: yaml, encoding: .utf8) != nil, !nodes.isEmpty, nodes.count <= Self.maximumCount,
              Set(nodes.map(\.name)).count == nodes.count else { throw NodeURIConversionError(.unavailable) }
        let reserved: Set<String> = ["DIRECT", "REJECT", "REJECT-DROP", "PASS", "PASS-RULE", "COMPATIBLE", "GLOBAL", "Velune"]
        for node in nodes {
            guard !node.name.isEmpty, node.name.utf8.count <= 128, !reserved.contains(node.name),
                  !node.name.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) || $0.properties.generalCategory == .format }),
                  ["ss", "vless", "trojan", "vmess", "hysteria2", "tuic", "anytls"].contains(node.type) else { throw NodeURIConversionError(.unavailable) }
        }
    }
    public static func digest(_ source: Data) -> String {
        SHA256.hash(data: source).map { String(format: "%02x", $0) }.joined()
    }

    public static func decodeReply(_ data: Data, source: Data) throws -> Self {
        struct Reply: Decodable {
            struct Conversion: Decodable {
                let schemaVersion: Int
                let sourceSHA256: String
                let yaml: String
                let nodes: [Node]
            }
            struct Failure: Decodable { let line: Int; let code: NodeURIConversionError.Reason }
            let schemaVersion: Int
            let conversion: Conversion?
            let failure: Failure?
        }
        guard !source.isEmpty, source.count <= maximumInputBytes,
              !data.isEmpty, data.count <= maximumResultBytes else { throw NodeURIConversionError(.unavailable) }
        let reply: Reply
        do { reply = try JSONDecoder().decode(Reply.self, from: data) }
        catch { throw NodeURIConversionError(.unavailable) }
        guard reply.schemaVersion == 1 else { throw NodeURIConversionError(.unavailable) }
        if let failure = reply.failure {
            guard reply.conversion == nil, failure.line >= 0, failure.line <= maximumInputBytes else {
                throw NodeURIConversionError(.unavailable)
            }
            throw NodeURIConversionError(failure.code, line: failure.line)
        }
        guard let value = reply.conversion, value.schemaVersion == 1, value.sourceSHA256 == digest(source) else {
            throw NodeURIConversionError(.unavailable)
        }
        return try Self(source: source, yaml: Data(value.yaml.utf8), nodes: value.nodes)
    }
}
public protocol NodeURIConverting: Sendable {
    func convert(_ source: Data) async throws -> ConvertedNodeProfile
}
