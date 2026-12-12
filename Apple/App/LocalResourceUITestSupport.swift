#if DEBUG && targetEnvironment(simulator)
import SwiftUI
import UniformTypeIdentifiers

enum LocalResourceUITestSupport {
    static var enabled: Bool {
        ProcessInfo.processInfo.environment["VELUNE_UI_TEST_LOCAL_ATTACHMENTS"] == "1" &&
            UUID(uuidString: ProcessInfo.processInfo.environment["VELUNE_UI_TEST_ROOT"] ?? "") != nil
    }
    static let profileName = "本地附件测试配置"
    static let configuration = Data("""
    mode: rule
    proxy-providers:
      nodes: {type: file, path: ./local/nodes.yaml}
    proxy-groups:
      - {name: Choice, type: select, use: [nodes]}
    rule-providers:
      domains: {type: file, path: ./local/rules.yaml, behavior: domain}
    rules: ["RULE-SET,domains,Choice", "MATCH,DIRECT"]
    dns:
      enable: true
      enhanced-mode: redir-host
      nameserver: [127.0.0.1]
    """.utf8)
    static func data(_ name: String) -> Data {
        switch name {
        case "nodes": Data("proxies: [{name: Local-Direct, type: direct}]\n".utf8)
        case "rules": Data("payload: ['+.first.velune.test']\n".utf8)
        case "replacement": Data("payload: ['+.second.velune.test', '+.third.velune.test']\n".utf8)
        default: Data("not a provider mapping\n".utf8)
        }
    }
    static func prepare(library: ProfileLibrary, service: PreparedConfigurationService) async throws {
        guard enabled, ProcessInfo.processInfo.environment["VELUNE_UI_TEST_LOCAL_EMPTY"] != "1" else { return }
        let records = try await library.records()
        let record: ProfileRecord
        if let existing = records.first(where: { $0.name == profileName }) { record = existing }
        else { record = try await library.importLocal(name: profileName, content: configuration, allowUnpreparedResources: true) }
        try await library.select(record.id)
        if ProcessInfo.processInfo.environment["VELUNE_UI_TEST_LOCAL_PREPARED"] == "1" {
            let inventory = try await service.localResourceInventory(profileID: record.id, expectedSourceRevision: record.revisionID)
            if inventory.state.matchingRevisionID == nil {
                let files = inventory.requirements.map { SnapshotResource(filename: $0.id, content: data($0.name == "nodes" ? "nodes" : "rules")) }
                _ = try await service.saveLocalResources(files, binding: inventory.state.binding, replacing: inventory.state.storedRevisionID)
                _ = try await service.prepareProfile(record.id)
            }
        }
    }
    static func read(_ url: URL, maximum: Int) async throws -> Data {
        if enabled, ProcessInfo.processInfo.environment["VELUNE_UI_TEST_LOCAL_READ_DELAY"] == "1" {
            // 只为测试提供实际文件读取前的取消窗口，不声称已中断 C 编译或磁盘调用。
            try await Task.sleep(for: .seconds(5))
        }
        return try await LocalResourceFileReader.readCancellable(url, maximumBytes: maximum)
    }
}
struct LocalResourceFixtureDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.plainText] }
    let data: Data
    init(data: Data) { self.data = data }
    init(configuration: ReadConfiguration) throws { data = configuration.file.regularFileContents ?? Data() }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        let wrapper = FileWrapper(regularFileWithContents: data)
        var attributes = wrapper.fileAttributes; attributes[FileAttributeKey.posixPermissions.rawValue] = 0o600
        wrapper.fileAttributes = attributes
        return wrapper
    }
}
#endif
