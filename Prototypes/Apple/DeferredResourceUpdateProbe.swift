import Foundation

private actor DeferredUpdateProbeFetcher: SubscriptionFetching, ResourceFetching {
    private var replies: [DownloadedSubscription]
    private(set) var resourceCalls = 0
    private(set) var etags: [String?] = []
    init(_ replies: [DownloadedSubscription]) { self.replies = replies }
    func fetch(_ url: URL, etag: String?) throws -> DownloadedSubscription {
        guard url.host == "example.invalid", !replies.isEmpty else { throw SubscriptionDownloadError.transport }
        etags.append(etag)
        return replies.removeFirst()
    }
    func fetchResource(_ url: URL, headers: [String: [String]], maximumSize: Int) throws -> Data {
        resourceCalls += 1
        throw ResourcePreparationError.invalidResource
    }
}
private struct DeferredUpdateProbeError: Error {}

enum DeferredResourceUpdateProbe {
    static func verify(root: URL) async throws {
        let source = Data("""
        mode: rule
        proxy-providers:
          nodes: {type: file, path: local/nodes.yaml}
        proxy-groups:
          - {name: Choice, type: select, use: [nodes]}
        rule-providers:
          domains: {type: file, path: local/rules.yaml, behavior: domain}
        rules: ["RULE-SET,domains,Choice", "MATCH,DIRECT"]
        dns: {enable: true, enhanced-mode: redir-host, nameserver: [127.0.0.1]}
        """.utf8)
        let next = source + Data("\n# synthetic updated source\n".utf8)
        let fetcher = DeferredUpdateProbeFetcher([
            DownloadedSubscription(content: source, etag: "seed"),
            DownloadedSubscription(content: next, etag: "next"),
            DownloadedSubscription(content: next, etag: "next", usage: SubscriptionUsage.parse("upload=3; download=5")),
            DownloadedSubscription(content: nil, etag: "next")
        ])
        let validator = try CoreProfileValidator(directory: root.appendingPathComponent("validation"), fetcher: fetcher)
        let secrets = KeychainProfileSecrets(service: "dev.velune.prototype.deferred-updates")
        let library = try ProfileLibrary(root: root.appendingPathComponent("library"), secrets: secrets, fetcher: fetcher, validator: validator)
        let service = try PreparedConfigurationService(library: library, directory: root.appendingPathComponent("prepared"), fetcher: fetcher)
        let local = try await library.importLocal(name: "Resource local", content: source, allowUnpreparedResources: true)
        let inventory = try await service.localResourceInventory(profileID: local.id, expectedSourceRevision: local.revisionID)
        let inputs = inventory.requirements.map { declaration in
            SnapshotResource(filename: declaration.id, content: Data((declaration.kind == .proxy
                ? "proxies: [{name: Local-Direct, type: direct}]\n" : "payload: ['+.velune.test']\n").utf8))
        }
        let saved = try await service.saveLocalResources(inputs, binding: inventory.state.binding, replacing: nil)
        let prepared = try await service.prepareProfile(local.id)
        guard prepared.profile.localAttachmentRevisionID == saved.state.matchingRevisionID else { throw DeferredUpdateProbeError() }
        do { _ = try await library.editLocal(local.id, content: next); throw DeferredUpdateProbeError() }
        catch ResourcePreparationError.missingAttachment {}
        guard try await library.content(for: local.id) == source,
              try await service.cachedProfile(local.id)?.snapshot == prepared.profile.snapshot else { throw DeferredUpdateProbeError() }
        let edited = try await library.editLocal(local.id, content: next, expectedRevisionID: local.revisionID, allowUnpreparedResources: true)
        let missing = try await service.localResourceInventory(profileID: local.id, expectedSourceRevision: edited.revisionID)
        guard missing.missing.count == 2, missing.state.matchingRevisionID == nil, missing.preparedRevisionID == nil,
              try await service.cachedProfile(local.id) == nil else { throw DeferredUpdateProbeError() }
        do { _ = try await service.saveLocalResources(inputs, binding: inventory.state.binding, replacing: saved.state.storedRevisionID); throw DeferredUpdateProbeError() }
        catch ProfileResourceFailure.sourceChanged {}
        let url = URL(string: "https://example.invalid/synthetic")!
        let remote = try await library.addSubscription(name: "Resource subscription", url: url, allowUnpreparedResources: true)
        do { _ = try await library.updateSubscription(remote.id); throw DeferredUpdateProbeError() }
        catch ResourcePreparationError.missingAttachment {}
        guard try await library.content(for: remote.id) == source else { throw DeferredUpdateProbeError() }
        let updated = try await library.updateSubscription(remote.id, expectedRevisionID: remote.revisionID, allowUnpreparedResources: true)
        guard updated.revisionID != remote.revisionID, updated.source == .subscription, updated.usage?.used == 8,
              try secrets.source(for: remote.id) == url, try await library.content(for: remote.id) == next else { throw DeferredUpdateProbeError() }
        let current = try await service.localResourceInventory(profileID: remote.id, expectedSourceRevision: updated.revisionID)
        guard current.missing.count == 2, current.preparedRevisionID == nil else { throw DeferredUpdateProbeError() }
        let unchanged = try await library.updateSubscription(remote.id, expectedRevisionID: updated.revisionID, allowUnpreparedResources: true)
        guard unchanged.revisionID == updated.revisionID, await fetcher.etags == [nil, "seed", "seed", "next"],
              await fetcher.resourceCalls == 0 else { throw DeferredUpdateProbeError() }
        _ = try await library.remove(remote.id); _ = try await library.remove(local.id)
        try await service.remove(remote.id); try await service.remove(local.id)
    }
}
