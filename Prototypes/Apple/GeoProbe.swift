import Foundation

private actor GeoProbeFetcher: ResourceFetching {
    let values: [String: Data]
    let corrupt: Bool
    private(set) var requested: [String] = []
    init(values: [String: Data], corrupt: Bool = false) { self.values = values; self.corrupt = corrupt }
    func fetchResource(_ url: URL, headers: [String: [String]], maximumSize: Int) async throws -> Data {
        guard url.host == "geo.velune.test", headers.isEmpty,
              let value = values[url.lastPathComponent], value.count <= maximumSize else { throw ResourcePreparationError.invalidResource }
        requested.append(url.lastPathComponent)
        return corrupt ? Data([0, 1, 2]) : value
    }
}

enum GeoProbe {
    private struct Outcome: Encodable {
        let name: String
        let assetNames: [String]
        let byteCounts: [Int]
        let digests: [String]
        let twoPhaseDiscovery: Bool
        let catalogBuilt: Bool
        let snapshotStreamed: Bool
        let coreStarted: Bool
        let privateDirectoryRemoved: Bool
        let corruptCandidateRetainedCache: Bool
    }
    private struct Report: Encodable {
        let schemaVersion = 1
        let scope = "apple-abi-geodata-preparation"
        let passed = true
        let cases: [Outcome]
    }
    static func verify(root: URL) async throws {
        var outcomes: [Outcome] = []
        for name in ["geosite", "geoip", "mmdb", "asn", "late-classical"] {
            outcomes.append(try await verify(name: name, root: root.appendingPathComponent(name)))
        }
        let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        try encoder.encode(Report(cases: outcomes)).write(to: documents.appendingPathComponent("geodata-probe-result.json"), options: .atomic)
    }
    private static func verify(name: String, root: URL) async throws -> Outcome {
        let late = name == "late-classical"
        let rule = ["geosite": "GEOSITE,cn", "geoip": "GEOIP,CN", "mmdb": "GEOIP,CN", "asn": "IP-ASN,64512"][name] ?? "RULE-SET,routes"
        let provider = late ? "rule-providers: {routes: {type: http, behavior: classical, url: 'https://geo.velune.test/routes'}}" : ""
        let source = Data("""
        mode: rule
        geodata-mode: \(name == "geoip")
        geox-url: {geoip: 'https://geo.velune.test/geoip', geosite: 'https://geo.velune.test/geosite', mmdb: 'https://geo.velune.test/mmdb', asn: 'https://geo.velune.test/asn'}
        \(provider)
        rules: ['\(rule),DIRECT', 'MATCH,REJECT']
        dns: {enable: true, enhanced-mode: redir-host, nameserver: [127.0.0.1]}
        """.utf8)
        var values = try GeoProbeVectors.decoded()
        values["routes"] = Data("payload: ['AND,((GEOSITE,cn),(GEOIP,CN))']".utf8)
        let expected = late ? ["geosite", "mmdb"] : [name]
        let fetcher = GeoProbeFetcher(values: values)
        let preparer = try CoreConfigurationPreparer(directory: root.appendingPathComponent("work"), fetcher: fetcher)
        let prepared = try await preparer.prepare(source)
        let requested = await fetcher.requested
        guard Set(requested) == Set(expected + (late ? ["routes"] : [])), requested.count == expected.count + (late ? 1 : 0),
              !late || requested.first == "routes" else { throw ResourcePreparationError.invalidResource }
        try catalog(prepared, directory: root.appendingPathComponent("catalog"))
        let profileID = UUID(), sourceRevision = UUID(), cacheRoot = root.appendingPathComponent("cache")
        let cache = PreparedProfileCache(root: cacheRoot)
        let saved = try await cache.save(profileID: profileID, sourceRevisionID: sourceRevision, source: source,
            yaml: prepared.yaml, resources: prepared.resources, catalog: nil, catalogAvailability: .unavailable)
        guard let loaded = try await PreparedProfileCache(root: cacheRoot).load(profileID: profileID,
            sourceRevisionID: sourceRevision, source: source), loaded.snapshot == saved.snapshot else { throw PreparationCacheError.invalidEntry }
        let entries = try await CoreResourceInventory.describe(source: source, prepared: loaded)
        let databases = entries.filter { $0.descriptor.kind == .geodata }
        guard databases.count == expected.count, databases.allSatisfy({ $0.file != nil && $0.descriptor.preparedPayloadCount == nil }) else {
            throw ResourcePreparationError.invalidResource
        }
        let snapshotRoot = root.appendingPathComponent("snapshots"), store = SnapshotStore(container: snapshotRoot)
        try await store.saveCandidate(loaded.snapshot); try await store.activate(loaded.snapshot.revisionID)
        let configuration = try SnapshotReader.activeConfiguration(in: snapshotRoot)
        guard configuration.runtimeResources.count == expected.count else { throw SnapshotError.invalidManifest }
        let runtimeRoot = root.appendingPathComponent("runtime")
        let runtime = try PacketRuntime(configuration: configuration.yaml, directory: runtimeRoot, outboundInterface: "",
                                        resourceLocations: configuration.runtimeResources)
        guard runtime.dnsReady else { runtime.stop(); throw ResourcePreparationError.invalidResource }
        runtime.stop()
        guard try FileManager.default.contentsOfDirectory(atPath: runtimeRoot.path).isEmpty else { throw ResourcePreparationError.invalidResource }
        let corrupt = try CoreConfigurationPreparer(directory: root.appendingPathComponent("corrupt"),
            fetcher: GeoProbeFetcher(values: values, corrupt: true))
        do { _ = try await corrupt.prepare(source); throw PreparationCacheError.invalidEntry }
        catch ResourcePreparationError.invalidResource {}
        guard let retained = try await cache.load(profileID: profileID, sourceRevisionID: sourceRevision, source: source),
              retained.snapshot == loaded.snapshot else { throw PreparationCacheError.invalidEntry }
        return Outcome(name: name, assetNames: databases.map { $0.descriptor.name }, byteCounts: databases.compactMap { $0.file?.byteCount },
            digests: databases.compactMap { $0.file?.digest }, twoPhaseDiscovery: late, catalogBuilt: true, snapshotStreamed: true,
            coreStarted: true, privateDirectoryRemoved: true, corruptCandidateRetainedCache: true)
    }
    private static func catalog(_ prepared: PreparedConfiguration, directory: URL) throws {
        try RuntimeResourceStager.stage(prepared.resources, in: directory)
        defer { try? FileManager.default.removeItem(at: directory) }
        var output = Data(repeating: 0, count: 1024 * 1024)
        let capacity = Int32(output.count)
        let length = output.withUnsafeMutableBytes { destination in
            prepared.yaml.withUnsafeBytes { source in
                directory.path.withCString {
                    VeluneBuildNodeCatalog(source.baseAddress!.assumingMemoryBound(to: CChar.self), Int32(source.count), $0,
                                           destination.baseAddress!.assumingMemoryBound(to: CChar.self), capacity)
                }
            }
        }
        guard length > 0 else { throw ResourcePreparationError.invalidResource }
        _ = try JSONSerialization.jsonObject(with: Data(output.prefix(Int(length))))
    }
}
