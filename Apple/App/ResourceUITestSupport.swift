#if DEBUG && targetEnvironment(simulator)
import Foundation

// 仅隔离模拟器测试启用；实际服务仍编译和发布缓存，替换的只有下载传输。
enum ResourceUITestSupport {
    static var enabled: Bool {
        let environment = ProcessInfo.processInfo.environment
        return environment["VELUNE_UI_TEST_RESOURCES"] == "1" && UUID(uuidString: environment["VELUNE_UI_TEST_ROOT"] ?? "") != nil
    }
    static let profileName = "资源准备测试配置"
    private static let resourceConfiguration = Data("""
    mode: rule
    proxy-providers:
      nodes:
        type: http
        url: https://resources.velune.test/nodes?token=synthetic-secret
        header: {Authorization: ['Bearer synthetic-header']}
    proxy-groups:
      - name: Choice
        type: select
        use: [nodes]
        url: http://127.0.0.1:9
    rule-providers:
      domains:
        type: http
        behavior: domain
        url: https://resources.velune.test/domains
      local:
        type: inline
        behavior: domain
        payload: ['+.static.velune.test']
    rules: ['RULE-SET,domains,Choice', 'RULE-SET,local,DIRECT', 'MATCH,Choice']
    dns:
      enable: true
      enhanced-mode: redir-host
      nameserver: [127.0.0.1]
    """.utf8)

    private static let memberConfiguration = Data("""
    mode: rule
    rule-providers:
      members:
        type: http
        behavior: classical
        url: https://resources.velune.test/members
      local:
        type: inline
        behavior: domain
        payload: ['+.static.velune.test']
    rules: ['RULE-SET,members,DIRECT', 'RULE-SET,local,DIRECT', 'MATCH,DIRECT']
    """.utf8)
    static var geoEnabled: Bool { enabled && ProcessInfo.processInfo.environment["VELUNE_UI_TEST_RESOURCE_GEO"] == "1" }
    private static let geoConfiguration = Data("""
    mode: rule
    geox-url: {geoip: 'https://resources.velune.test/geoip', geosite: 'https://resources.velune.test/geosite', mmdb: 'https://resources.velune.test/mmdb', asn: 'https://resources.velune.test/asn'}
    rules: ['GEOSITE,cn,DIRECT', 'GEOIP,CN,DIRECT', 'IP-ASN,64512,DIRECT', 'MATCH,REJECT']
    dns: {enable: true, enhanced-mode: redir-host, nameserver: [127.0.0.1]}
    """.utf8)
    static var mrsEnabled: Bool { enabled && ProcessInfo.processInfo.environment["VELUNE_UI_TEST_RESOURCE_MRS"] == "1" }
    private static let mrsConfiguration = Data("""
    mode: rule
    rule-providers:
      domains:
        type: http
        behavior: domain
        format: mrs
        url: https://resources.velune.test/domains-mrs
    rules: ['RULE-SET,domains,DIRECT', 'MATCH,REJECT']
    dns: {enable: true, enhanced-mode: redir-host, nameserver: [127.0.0.1]}
    """.utf8)
    static var membersEnabled: Bool { enabled && ProcessInfo.processInfo.environment["VELUNE_UI_TEST_RESOURCE_MEMBERS"] == "1" }
    static var configuration: Data {
        if ProcessInfo.processInfo.environment["VELUNE_UI_TEST_RESOURCE_EMPTY"] == "1" { return Data("mode: rule\nrules: ['MATCH,DIRECT']\n".utf8) }
        if geoEnabled { return geoConfiguration }
        if mrsEnabled { return mrsConfiguration }
        return membersEnabled ? memberConfiguration : resourceConfiguration
    }

    static func prepare(library: ProfileLibrary, service: PreparedConfigurationService, fetcher: ResourceUITestFetcher) async throws {
        let records = try await library.records()
        if !records.contains(where: { $0.name == profileName }) {
            let record = try await library.importLocal(name: profileName, content: configuration)
            if ProcessInfo.processInfo.environment["VELUNE_UI_TEST_RESOURCE_PREPARED"] == "1" { _ = try await service.prepareProfile(record.id, force: true) }
        }
        await fetcher.enableUpdates()
    }
}
actor ResourceUITestFetcher: ResourceFetching {
    private var updates = false
    func enableUpdates() { updates = true }
    func fetchResource(_ url: URL, headers: [String: [String]], maximumSize: Int) async throws -> Data {
        guard url.host == "resources.velune.test" else { throw SubscriptionDownloadError.invalidURL }
        if updates {
            if ProcessInfo.processInfo.environment["VELUNE_UI_TEST_RESOURCE_FAILURE"] == "1" { throw SubscriptionDownloadError.httpStatus(503) }
            if ProcessInfo.processInfo.environment["VELUNE_UI_TEST_RESOURCE_DELAY"] == "1" { try await Task.sleep(for: .seconds(5)) }
        }
        if ResourceUITestSupport.geoEnabled {
            if updates && ProcessInfo.processInfo.environment["VELUNE_UI_TEST_GEO_BAD_UPDATE"] == "1" { return Data([0, 1, 2]) }
            return try GeoUITestFixtures.data(name: url.lastPathComponent)
        }
        if ResourceUITestSupport.mrsEnabled && url.path == "/domains-mrs" {
            if updates && ProcessInfo.processInfo.environment["VELUNE_UI_TEST_MRS_BAD_UPDATE"] == "1" { return Data([0, 1, 2]) }
            guard let data = Data(base64Encoded: "KLUv/QQA9QEAxAJNUlMBAALIAAEAAHVVVKqqqgAAABd0c2V0LmVudWxldi5vdGhjY2FleC5lKwYAIKBOcisjahJgIZfMaQHerPDB") else { throw ResourcePreparationError.invalidResource }
            return data
        }
        if url.path == "/members" {
            var values = (0..<20).map { "DOMAIN,item-\($0).velune.test" }
            values[17] = "DOMAIN-REGEX,^" + String(repeating: "[a-z]", count: 260) + "velune-tail-token$"
            return try JSONSerialization.data(withJSONObject: ["payload": values])
        }
        let text: String
        if url.path == "/nodes" {
            text = updates ? "proxies:\n - {name: Prepared A, type: direct}\n - {name: Prepared B, type: direct}\n" : "proxies:\n - {name: Prepared A, type: direct}\n"
        } else if url.path == "/domains" {
            text = updates ? "payload: ['+.first.velune.test', '+.second.velune.test']\n" : "payload: ['+.first.velune.test']\n"
        } else { throw SubscriptionDownloadError.invalidURL }
        return Data(text.utf8)
    }
}
#endif
