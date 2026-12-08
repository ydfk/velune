import Foundation

private actor ProbeResourceFetcher: ResourceFetching {
    private var count = 0
    private var failing = false
    func failures(_ value: Bool) { failing = value }
    func requests() -> Int { count }
    func fetchResource(_ url: URL, headers: [String: [String]], maximumSize: Int) async throws -> Data {
        count += 1
        guard !failing, url.host == "example.invalid" else { throw ResourcePreparationError.invalidResource }
        return Data("proxies:\n  - {name: cached-direct, type: direct}\n".utf8)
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
            rules: ["MATCH,Choice"]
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
            stage = "编辑源版本"
            _ = try await library.editLocal(record.id, content: Data("mode: direct\nrules: [\"MATCH,DIRECT\"]\n".utf8))
            guard try await service.cachedProfile(record.id) == nil else { return "旧版本准备结果未失效" }
            stage = "实际核心加载"
            let runtime = try PacketRuntime(configuration: first.profile.snapshot.yaml,
                directory: root.appendingPathComponent("runtime"), outboundInterface: "")
            defer { runtime.stop() }
            let actual = try runtime.control(CoreControlRequest(.members, group: "Choice"))
            guard actual.members?.items.first?.name == "cached-direct" else { return "冻结缓存无法用于实际核心" }
            return "准备缓存复用、目录、过期回退与版本失效通过"
        } catch { return "准备缓存验证失败（\(stage)）" }
    }
}
