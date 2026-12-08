import Foundation

private struct SyntheticResourceFetcher: ResourceFetching {
    func fetchResource(_ url: URL, headers: [String: [String]], maximumSize: Int) async throws -> Data {
        guard url.host == "example.invalid", headers["Authorization"] == ["Bearer synthetic-fixture"] else {
            throw ResourcePreparationError.invalidResource
        }
        return Data("proxies:\n  - name: local-direct\n    type: direct\n".utf8)
    }
}

enum ResourceProbe {
    static func run() async -> String {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("velune-resources-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        do {
            let preparer = try CoreConfigurationPreparer(
                directory: root.appendingPathComponent("preparation"), fetcher: SyntheticResourceFetcher()
            )
            let content = Data("""
            mode: rule
            proxy-providers:
              nodes:
                type: http
                url: https://example.invalid/nodes
                header:
                  Authorization: ["Bearer synthetic-fixture"]
            proxy-groups:
              - name: Policy
                type: select
                use: [nodes]
            rule-providers:
              domains:
                type: file
                path: ./rules.yaml
                behavior: domain
            rules:
              - RULE-SET,domains,Policy
              - MATCH,DIRECT
            dns:
              enable: true
              enhanced-mode: redir-host
              nameserver: [127.0.0.1]
            """.utf8)
            let prepared = try await preparer.prepare(
                content, localResources: ["rules.yaml": Data("payload:\n  - example.test\n".utf8)]
            )
            guard prepared.resources.count == 2, !String(decoding: prepared.yaml, as: UTF8.self).contains("synthetic-fixture") else {
                return "资源准备结果不一致"
            }
            let store = SnapshotStore(container: root.appendingPathComponent("snapshots"))
            let snapshot = RuntimeSnapshot(profileID: UUID(), yaml: prepared.yaml, resources: prepared.resources)
            try await store.saveCandidate(snapshot)
            try await store.activate(snapshot.revisionID)
            let restored = try await store.active()
            guard restored == snapshot else { return "资源快照读回不一致" }
            let runtime = try PacketRuntime(configuration: restored.yaml, directory: root.appendingPathComponent("runtime"), outboundInterface: "")
            defer { runtime.stop() }
            guard runtime.dnsReady else { return "冻结配置的 DNS 未就绪" }
            return "合成资源准备、快照读回与实际内核加载通过"
        } catch {
            return "资源准备验证失败"
        }
    }
}
