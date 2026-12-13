#if DEBUG && targetEnvironment(simulator)
import Foundation

actor ProfileRevisionUITestFetcher: SubscriptionFetching {
    private var seeding = false
    func seedNext() { seeding = true }
    func fetch(_ url: URL, etag: String?) async throws -> DownloadedSubscription {
        guard url.host == "example.invalid" else { throw SubscriptionDownloadError.transport }
        if seeding {
            seeding = false
            return DownloadedSubscription(content: ProfileRevisionUITestSupport.source, etag: "seed")
        }
        if ProcessInfo.processInfo.environment["VELUNE_UI_TEST_REVISION_DELAY"] == "1" {
            // 仅提供合成响应之前的取消窗口；不代表真实网络或内核调用已被中断。
            try await Task.sleep(for: .seconds(5))
        }
        if ProcessInfo.processInfo.environment["VELUNE_UI_TEST_REVISION_INVALID"] == "1" {
            return DownloadedSubscription(content: Data("mode: rule\nrules:\n  - MATCH,Missing-candidate\n".utf8), etag: "invalid")
        }
        if etag == "updated" { return DownloadedSubscription(content: nil, etag: "updated") }
        return DownloadedSubscription(content: ProfileRevisionUITestSupport.updated, etag: "updated",
                                      usage: SubscriptionUsage.parse("upload=3; download=5; total=100"))
    }
}
enum ProfileRevisionUITestSupport {
    static var enabled: Bool {
        ProcessInfo.processInfo.environment["VELUNE_UI_TEST_REVISION"] == "1" &&
            UUID(uuidString: ProcessInfo.processInfo.environment["VELUNE_UI_TEST_ROOT"] ?? "") != nil
    }
    static var remote: Bool { ProcessInfo.processInfo.environment["VELUNE_UI_TEST_REVISION_REMOTE"] == "1" }
    static var name: String { remote ? "资源订阅测试配置" : "资源编辑测试配置" }
    static let source = LocalResourceUITestSupport.configuration
    static let updated = source + Data("\n# synthetic subscription revision\n".utf8)
    static func prepare(library: ProfileLibrary, fetcher: ProfileRevisionUITestFetcher) async throws {
        guard enabled else { return }
        let existing = try await library.records().first(where: { $0.name == name })
        let profile: ProfileRecord
        if let existing { profile = existing }
        else if remote {
            await fetcher.seedNext()
            profile = try await library.addSubscription(name: name, url: URL(string: ProcessInfo.processInfo.environment["VELUNE_UI_TEST_SUBSCRIPTION_LONG"] == "1" ?
                                                            "https://example.invalid/" + String(repeating: "x", count: 2048) : "https://example.invalid/synthetic")!,
                                                        allowUnpreparedResources: true)
        } else {
            let content = ProcessInfo.processInfo.environment["VELUNE_UI_TEST_REVISION_SIMPLE"] == "1" ? Data("mode: rule\nrules:\n  - MATCH,DIRECT\n".utf8) : source
            profile = try await library.importLocal(name: name, content: content, allowUnpreparedResources: true)
        }
        try await library.select(profile.id)
    }
    static func changeSource(library: ProfileLibrary, id: UUID) async throws {
        let content = try await library.content(for: id)
        _ = try await library.editLocal(id, content: content + Data("\n# synthetic other local edit\n".utf8), allowUnpreparedResources: true)
    }
}
#endif
