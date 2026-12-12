import Foundation

private actor ProbeResourceFetcher: ResourceFetching {
    private var count = 0
    private var failing = false
    private var newer = false
    private var blocking = false
    private var continuation: CheckedContinuation<Void, Never>?
    private var waiter: CheckedContinuation<Void, Never>?
    func blockNext() { blocking = true }
    func waitForDownload() async { if continuation != nil { return }; await withCheckedContinuation { waiter = $0 } }
    func resumeDownload() { continuation?.resume(); continuation = nil }
    func failures(_ value: Bool) { failing = value }
    func requests() -> Int { count }
    func updatedContent() { newer = true }
    func fetchResource(_ url: URL, headers: [String: [String]], maximumSize: Int) async throws -> Data {
        count += 1
        if blocking {
            blocking = false
            await withCheckedContinuation { continuation = $0; waiter?.resume(); waiter = nil }
        }
        try Task.checkCancellation()
        guard !failing, url.host == "example.invalid" else { throw ResourcePreparationError.invalidResource }
        if url.path == "/rules" {
            return Data((newer ? "payload: ['+.first.velune.test', '+.second.velune.test']\n" : "payload: ['+.first.velune.test']\n").utf8)
        }
        return Data((newer ? "proxies:\n  - {name: cached-new, type: direct}\n" : "proxies:\n  - {name: cached-direct, type: direct}\n").utf8)
    }
}

private struct ProbePreparationValidator: ProfileValidating {
    let preparer: CoreConfigurationPreparer
    func validate(_ content: Data) async throws { _ = try await preparer.prepare(content) }
}

private final class ProbePreparationClock: @unchecked Sendable {
    private let lock = NSLock()
    private var date = Date(timeIntervalSince1970: 1800000000)
    func now() -> Date { lock.withLock { date } }
    func advance() { lock.withLock { date = date.addingTimeInterval(7200) } }
}

enum PreparationProbe {
    static func run() async -> String {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("velune-preparation-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        var stage = "初始化"
        do {
            let fetcher = ProbeResourceFetcher(), clock = ProbePreparationClock()
            let validator = ProbePreparationValidator(preparer: try CoreConfigurationPreparer(
                directory: root.appendingPathComponent("validation"), fetcher: fetcher))
            let library = try ProfileLibrary(root: root.appendingPathComponent("library"),
                secrets: KeychainProfileSecrets(service: "dev.velune.prototype.preparation"),
                fetcher: SubscriptionDownloader(), validator: validator)
            let yaml = Data("""
            mode: rule
            proxy-providers:
              nodes:
                type: http
                url: https://example.invalid/nodes
            proxy-groups:
              - name: Choice
                type: select
                use: [nodes]
                url: http://127.0.0.1:9
            rule-providers:
              remote-domain:
                type: http
                behavior: domain
                url: https://example.invalid/rules
              local-domain:
                type: inline
                behavior: domain
                payload: ['+.local.velune.test']
            rules: ["RULE-SET,remote-domain,Choice", "RULE-SET,local-domain,DIRECT", "MATCH,Choice"]
            dns:
              enable: true
              enhanced-mode: redir-host
              nameserver: [127.0.0.1]
            """.utf8)
            stage = "导入资源配置"
            let record = try await library.importLocal(name: "Preparation fixture", content: yaml)
            let service = try PreparedConfigurationService(library: library, directory: root.appendingPathComponent("prepared"),
                                                          fetcher: fetcher, now: { clock.now() })
            stage = "首次准备"
            let first = try await service.prepareProfile(record.id)
            let count = await fetcher.requests()
            stage = "缓存命中"
            let reused = try await service.prepareProfile(record.id)
            guard first.profile.snapshot == reused.profile.snapshot, await fetcher.requests() == count,
                  first.profile.catalog?.groups.first(where: { $0.name == "Choice" })?.members.first?.name == "cached-direct" else {
                return "准备缓存复用或目录验证失败"
            }
            stage = "资源清单"
            let inventory = try await service.resourceInventory(profileID: record.id, expectedSourceRevision: record.revisionID)
            guard inventory.entries.count == 3, inventory.entries.filter({ $0.file != nil }).count == 2,
                  inventory.entries.allSatisfy({ $0.descriptor.preparedPayloadCount == 1 }) else { return "资源清单计数不一致" }
            let activeContainer = root.appendingPathComponent("active-runtime")
            let activeStore = SnapshotStore(container: activeContainer)
            try await activeStore.saveCandidate(first.profile.snapshot)
            try await activeStore.activate(first.profile.snapshot.revisionID)
            await fetcher.failures(true)
            clock.advance()
            stage = "过期回退"
            let fallback = try await service.prepareProfile(record.id)
            guard fallback.usingPreviousAfterFailure, fallback.profile.snapshot == first.profile.snapshot,
                  await fetcher.requests() == count + 1 else { return "准备缓存回退验证失败" }
            do {
                _ = try await service.prepareProfile(record.id, force: true)
                return "强制刷新未报告失败"
            } catch {}
            guard try await service.cachedProfile(record.id)?.snapshot == first.profile.snapshot else { return "失败刷新覆盖了旧缓存" }
            stage = "资源更新失败保留"
            do {
                _ = try await service.refreshResources(profileID: record.id, expectedSourceRevision: record.revisionID)
                return "资源刷新未报告失败"
            } catch ProfileResourceFailure.invalidResource {}
            let retained = try await service.resourceInventory(profileID: record.id, expectedSourceRevision: record.revisionID)
            guard retained == inventory else { return "失败刷新改变了核对结果" }
            stage = "资源更新发布"
            await fetcher.failures(false); await fetcher.updatedContent()
            await fetcher.blockNext()
            let validUpdate = Task { try await service.refreshResources(profileID: record.id, expectedSourceRevision: record.revisionID) }
            await fetcher.waitForDownload()
            do {
                _ = try await service.refreshResources(profileID: record.id, expectedSourceRevision: UUID())
                await fetcher.resumeDownload()
                _ = try? await validUpdate.value
                return "过期请求未被拒绝"
            } catch ProfileResourceFailure.sourceChanged {}
            await fetcher.resumeDownload()
            let updated = try await validUpdate.value
            guard updated.preparedRevisionID != inventory.preparedRevisionID,
                  updated.entries.first(where: { $0.descriptor.name == "remote-domain" })?.descriptor.preparedPayloadCount == 2,
                  updated.entries.first(where: { $0.descriptor.name == "nodes" })?.file?.digest != inventory.entries.first(where: { $0.descriptor.name == "nodes" })?.file?.digest,
                  try await activeStore.active() == first.profile.snapshot,
                  try await library.content(for: record.id) == yaml else { return "资源更新改变了运行快照或原文" }
            stage = "编辑源版本"
            _ = try await library.editLocal(record.id, content: Data("mode: direct\nrules: [\"MATCH,DIRECT\"]\n".utf8))
            guard try await service.cachedProfile(record.id) == nil else { return "旧版本准备结果未失效" }
            do {
                _ = try await service.resourceInventory(profileID: record.id, expectedSourceRevision: record.revisionID)
                return "旧源版本资源清单仍可读取"
            } catch ProfileResourceFailure.sourceChanged {}
            stage = "实际核心加载"
            let runtime = try PacketRuntime(configuration: first.profile.snapshot.yaml,
                directory: root.appendingPathComponent("runtime"), outboundInterface: "")
            defer { runtime.stop() }
            let actual = try runtime.control(CoreControlRequest(.members, group: "Choice"))
            guard actual.members?.items.first?.name == "cached-direct" else { return "冻结缓存无法用于实际核心" }
            return "准备缓存复用、目录、过期回退、资源更新隔离与版本失效通过"
        } catch { return "准备缓存验证失败（\(stage)）" }
    }
}
