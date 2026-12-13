import Foundation

private actor NodeURIProbeFetcher: SubscriptionFetching {
    private(set) var calls = 0
    func fetch(_ url: URL, etag: String?) async throws -> DownloadedSubscription {
        calls += 1; throw ProfileLibraryError.invalidSource
    }
}
enum NodeURIProbe {
    private struct Outcome: Encodable {
        let inputBytes: Int
        let nodes: Int
        let types: [String]
        let base64List: Bool
        let previewPreservedLibrary: Bool
        let sourceSavedExact: Bool
        let reopenedExact: Bool
        let noNetworkFetches: Bool
        let abiBoundsChecked: Bool
        let rejectedLine: Int
    }
    static func verify() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("velune-uri-probe-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let converter = try CoreNodeURIConverter(directory: root.appendingPathComponent("conversion"))
        let validator = try CoreProfileValidator(directory: root.appendingPathComponent("validation"))
        let fetcher = NodeURIProbeFetcher(), libraryRoot = root.appendingPathComponent("library")
        let secrets = KeychainProfileSecrets(service: "dev.velune.prototype.uri-probe")
        let library = try ProfileLibrary(root: libraryRoot, secrets: secrets, fetcher: fetcher, validator: validator)
        let plain = """
        ss://aes-128-gcm:synthetic%2Buri@example.invalid:443#SS
        vless://b76da8b5-2c12-44c9-b3b3-73df285fd889@example.invalid:443?security=tls&type=ws&host=ws.example.invalid&path=%2Fweb#VLESS
        trojan://synthetic%3Auri@example.invalid:443?type=grpc&serviceName=synthetic#Trojan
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
            let records = try await library.records(), selected = try await library.selectedProfileID()
            let journal = try await library.pendingSyncChanges()
            let result = try await converter.convert(source)
            guard result.nodes.map(\.type) == expectedTypes,
                  result.sourceSHA256 == ConvertedNodeProfile.digest(source),
                  try await library.records() == records, try await library.selectedProfileID() == selected,
                  try await library.pendingSyncChanges() == journal else { throw ProfileLibraryError.invalidContent }
            let record = try await library.importLocal(name: "URI 合成配置 " + String(index), content: result.yaml)
            guard record.source == .local, try await library.content(for: record.id) == result.yaml,
                  try await library.selectedProfileID() == selected else { throw ProfileLibraryError.invalidContent }
            let reopened = try ProfileLibrary(root: libraryRoot, secrets: secrets, fetcher: fetcher, validator: validator)
            guard try await reopened.content(for: record.id) == result.yaml,
                  try await reopened.records().contains(where: { $0.id == record.id && $0.source == .local }),
                  await fetcher.calls == 0 else { throw ProfileLibraryError.invalidContent }
            if index == 0 { try await library.select(record.id) }
            let bad = Data(("trojan://synthetic@example.invalid:443\nvless://b76da8b5-2c12-44c9-b3b3-73df285fd889@example.invalid:443?type=ws&ed=bad").utf8)
            do { _ = try await converter.convert(bad); throw ProfileLibraryError.invalidContent }
            catch let issue as NodeURIConversionError {
                guard issue.reason == .invalidParameters, issue.line == 2 else { throw ProfileLibraryError.invalidContent }
            }
            try checkABI(source: source, directory: root.path)
            outcomes.append(Outcome(inputBytes: source.count, nodes: result.nodes.count, types: result.nodes.map(\.type),
                base64List: index == 1, previewPreservedLibrary: true, sourceSavedExact: true,
                reopenedExact: true, noNetworkFetches: true, abiBoundsChecked: true, rejectedLine: 2))
        }
        guard try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("conversion").path).isEmpty else {
            throw ProfileLibraryError.invalidContent
        }
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(outcomes).write(to: documents.appendingPathComponent("node-uri-probe-result.json"), options: .atomic)
    }
    private static func checkABI(source: Data, directory: String) throws {
        guard VeluneConvertNodeURIs(nil, 1, nil, nil, 1) == -1 else { throw ProfileLibraryError.invalidContent }
        var byte: CChar = 0
        let statuses = source.withUnsafeBytes { input in
            directory.withCString { path in
                withUnsafeMutablePointer(to: &byte) { output in
                    let content = input.baseAddress!.assumingMemoryBound(to: CChar.self)
                    return [
                        VeluneConvertNodeURIs(content, 0, path, output, 1),
                        VeluneConvertNodeURIs(content, Int32(ConvertedNodeProfile.maximumInputBytes + 1), path, output, 1),
                        VeluneConvertNodeURIs(content, Int32(input.count), path, output, 0),
                        VeluneConvertNodeURIs(content, Int32(input.count), path, output, Int32(ConvertedNodeProfile.maximumResultBytes + 1)),
                        VeluneConvertNodeURIs(content, Int32(input.count), path, output, 1)
                    ]
                }
            }
        }
        guard statuses == [-1, -1, -1, -1, -7] else { throw ProfileLibraryError.invalidContent }
    }
}
