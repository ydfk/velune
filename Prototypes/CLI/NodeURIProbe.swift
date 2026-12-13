import Foundation

@main struct NodeURICLIProbe {
    private struct Outcome: Encodable {
        let platform = "macos-arm64"
        let inputBytes: Int
        let nodes: Int
        let types: [String]
        let base64List: Bool
        let rejectedLine: Int
        let workspaceRemoved: Bool
    }
    static func main() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("velune-uri-cli-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let converter = try CoreNodeURIConverter(directory: root)
        let plain = """
        ss://aes-128-gcm:synthetic%2Bcli@example.invalid:443#SS
        vless://b76da8b5-2c12-44c9-b3b3-73df285fd889@[2001:db8::20]:443?security=tls&type=ws&host=ws.example.invalid&path=%2Fweb#VLESS
        trojan://synthetic%3Acli@example.invalid:443?type=grpc&serviceName=synthetic#Trojan
        """
        let vmessJSON = try JSONSerialization.data(withJSONObject: [
            "v": "2", "ps": "合成 VMess JSON", "add": "example.invalid", "port": 443,
            "id": "b76da8b5-2c12-44c9-b3b3-73df285fd889", "aid": 0, "net": "grpc",
            "path": "synthetic", "tls": "tls"
        ])
        let extended = plain + "\n" + [
            "vmess://b76da8b5-2c12-44c9-b3b3-73df285fd889@example.invalid:443?security=tls&type=ws&path=%2Fweb#VMess",
            "vmess://" + vmessJSON.base64EncodedString(),
            "hy2://synthetic%2B%3Auri@example.invalid:443?sni=tls.example.invalid#Hysteria2",
            "tuic://b76da8b5-2c12-44c9-b3b3-73df285fd889:synthetic%2B%3Auri@example.invalid:443?udp_relay_mode=quic#TUIC",
            "anytls://synthetic%2B%3Auri@example.invalid:443?sni=tls.example.invalid#AnyTLS"
        ].joined(separator: "\n")
        let expectedTypes = ["ss", "vless", "trojan", "vmess", "vmess", "hysteria2", "tuic", "anytls"]
        var outcomes: [Outcome] = []
        for (index, source) in [Data(extended.utf8), Data(Data(extended.utf8).base64EncodedString().utf8)].enumerated() {
            let result = try await converter.convert(source)
            guard result.nodes.map(\.type) == expectedTypes,
                  result.sourceSHA256 == ConvertedNodeProfile.digest(source), !result.yaml.isEmpty else {
                throw NodeURIConversionError(.unavailable)
            }
            let bad = Data(("trojan://synthetic@example.invalid:443\nvless://b76da8b5-2c12-44c9-b3b3-73df285fd889@example.invalid:443?type=ws&ed=bad").utf8)
            do { _ = try await converter.convert(bad); throw NodeURIConversionError(.unavailable) }
            catch let issue as NodeURIConversionError {
                guard issue.reason == .invalidParameters, issue.line == 2 else { throw NodeURIConversionError(.unavailable) }
            }
            guard try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty else { throw NodeURIConversionError(.unavailable) }
            outcomes.append(Outcome(inputBytes: source.count, nodes: result.nodes.count, types: result.nodes.map(\.type),
                base64List: index == 1, rejectedLine: 2, workspaceRemoved: true))
        }
        let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        FileHandle.standardOutput.write(try encoder.encode(outcomes))
        FileHandle.standardOutput.write(Data("\n".utf8))
    }
}
