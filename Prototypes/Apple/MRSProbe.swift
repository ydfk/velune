import Foundation

// 固定上游公开 ConvertToMrs 从下列合成 text 生成；仅两个 Probe 目标编译本文件。
private struct MRSProbeFetcher: ResourceFetching {
    let resource: Data
    func fetchResource(_ url: URL, headers: [String: [String]], maximumSize: Int) async throws -> Data {
        guard url.host == "example.invalid", resource.count <= maximumSize else { throw ResourcePreparationError.invalidResource }
        return resource
    }
}

enum MRSProbe {
    private struct Outcome: Encodable {
        let behavior: String
        let sourceType: String
        let binarySHA256: String
        let compiledSHA256: String
        let preparedCount: Int
        let binaryReopened: Bool
        let frozenRulesRead: Bool
        let coreStarted: Bool
        let corruptCandidateRetainedCache: Bool
    }
    private struct Report: Encodable {
        let schemaVersion = 1
        let scope = "apple-abi-mrs-preparation"
        let passed = true
        let cases: [Outcome]
    }
    static func verify(root: URL) async throws {
        let vectors = [
            ("domain", "KLUv/QQA9QEAxAJNUlMBAALIAAEAAHVVVKqqqgAAABd0c2V0LmVudWxldi5vdGhjY2FleC5lKwYAIKBOcisjahJgIZfMaQHerPDB"),
            ("ipcidr", "KLUv/QQADQEAcE1SUwEBAAIAAAAA//9/BwBgAhBgZgI7N01zogpmDA4O9zYqgQ==")
        ]
        var outcomes: [Outcome] = []
        for (behavior, base64) in vectors {
            guard let binary = Data(base64Encoded: base64) else { throw ResourcePreparationError.invalidResource }
            for kind in ["file", "http"] {
                outcomes.append(try await verify(binary: binary, behavior: behavior, kind: kind,
                                                root: root.appendingPathComponent("mrs-" + behavior + "-" + kind)))
            }
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        try encoder.encode(Report(cases: outcomes)).write(to: documents.appendingPathComponent("mrs-probe-result.json"), options: .atomic)
    }
    private static func verify(binary: Data, behavior: String, kind: String, root: URL) async throws -> Outcome {
        let location = kind == "file" ? "path: rules/" + behavior + ".mrs" : "url: https://example.invalid/" + behavior + ".mrs"
        let source = Data("""
        mode: rule
        rule-providers:
          routes:
            type: \(kind)
            \(location)
            format: mrs
            behavior: \(behavior)
        rules: ['RULE-SET,routes,DIRECT', 'MATCH,REJECT']
        dns: {enable: true, enhanced-mode: redir-host, nameserver: [127.0.0.1]}
        """.utf8)
        let profileID = UUID(), sourceRevision = UUID()
        let binding = try LocalResourceAttachmentBinding(profileID: profileID, sourceRevisionID: sourceRevision, source: source)
        let identifier = SnapshotReader.digest(Data("rule\0routes".utf8)) + ".dat"
        let attachmentRoot = root.appendingPathComponent("attachments")
        let saved = try await LocalResourceAttachmentStore(root: attachmentRoot).save(
            [SnapshotResource(filename: identifier, content: binary)], for: binding, replacing: nil)
        guard let reopened = try await LocalResourceAttachmentStore(root: attachmentRoot).load(for: binding),
              reopened == saved, reopened.resources.first?.content == binary else { throw ResourcePreparationError.invalidResource }
        let preparer = try CoreConfigurationPreparer(directory: root.appendingPathComponent("work"),
                                                     fetcher: MRSProbeFetcher(resource: binary))
        let inputs = ["rules/" + behavior + ".mrs": binary]
        let prepared = try await preparer.prepare(source, localResources: kind == "file" ? inputs : [:])
        let cacheRoot = root.appendingPathComponent("cache")
        let cached = try await PreparedProfileCache(root: cacheRoot).save(profileID: profileID, sourceRevisionID: sourceRevision,
            source: source, yaml: prepared.yaml, resources: prepared.resources, catalog: nil, catalogAvailability: .unavailable,
            localAttachmentRevisionID: saved.revisionID)
        let cache = PreparedProfileCache(root: cacheRoot)
        guard let loaded = try await cache.load(profileID: profileID, sourceRevisionID: sourceRevision, source: source,
                                                localAttachmentRevisionID: saved.revisionID),
              loaded.snapshot == cached.snapshot, loaded.snapshot.resources.first?.content == binary else {
            throw ResourcePreparationError.invalidResource
        }
        let entries = try await CoreResourceInventory.describe(source: source, prepared: loaded)
        guard entries.count == 1, entries[0].descriptor.format == "mrs",
              entries[0].descriptor.sourceType.rawValue == kind,
              entries[0].descriptor.preparedPayloadCount == 2,
              entries[0].file?.digest == SnapshotReader.digest(binary) else { throw ResourcePreparationError.invalidResource }
        let rules = try await CoreResourceRules.read(loaded.snapshot.yaml, query: ResourceRuleQuery(providerID: identifier))
        let expected = behavior == "domain" ? ["+.echo.velune.test", "exact.velune.test"] : ["127.0.0.1/32", "::1/128"]
        guard rules.page?.items.map(\.preview) == expected else { throw ResourcePreparationError.invalidResource }
        // 失败候选只在独立准备目录处理，不应改变已发布缓存。
        let corrupt = try CoreConfigurationPreparer(directory: root.appendingPathComponent("bad-work"),
                                                    fetcher: MRSProbeFetcher(resource: Data([0, 1, 2])))
        do {
            _ = try await corrupt.prepare(source, localResources: ["rules/" + behavior + ".mrs": Data([0, 1, 2])])
            throw PreparationCacheError.invalidEntry
        } catch ResourcePreparationError.invalidResource {}
        guard let after = try await cache.load(profileID: profileID, sourceRevisionID: sourceRevision, source: source,
                                               localAttachmentRevisionID: saved.revisionID),
              after.snapshot == loaded.snapshot else { throw PreparationCacheError.invalidEntry }
        let runtime = try PacketRuntime(configuration: loaded.snapshot.yaml, directory: root.appendingPathComponent("runtime"),
                                        outboundInterface: "")
        defer { runtime.stop() }
        guard runtime.dnsReady else { throw ResourcePreparationError.invalidResource }
        return Outcome(behavior: behavior, sourceType: kind, binarySHA256: SnapshotReader.digest(binary),
            compiledSHA256: SnapshotReader.digest(loaded.snapshot.yaml), preparedCount: 2,
            binaryReopened: true, frozenRulesRead: true, coreStarted: true, corruptCandidateRetainedCache: true)
    }
}
