import Foundation

private actor OfflineBackupFetcher: ResourceFetching {
    private(set) var calls = 0
    func fetchResource(_ url: URL, headers: [String: [String]], maximumSize: Int) throws -> Data {
        calls += 1; throw ResourcePreparationError.invalidResource
    }
}

enum BackupProbe {
    static func run() async -> String {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("velune-backup-probe-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        do {
            guard let fixture = Bundle.main.url(forResource: "backup-v1-vector", withExtension: "json") else { return "备份向量资源缺失" }
            let values = try JSONDecoder().decode([String: String].self, from: Data(contentsOf: fixture))
            guard let hex = values["fileHex"], let password = values["password"] else { return "备份向量内容缺失" }
            var file = Data(), position = hex.startIndex
            while position < hex.endIndex {
                let end = hex.index(position, offsetBy: 2)
                guard let byte = UInt8(hex[position..<end], radix: 16) else { return "备份向量编码无效" }
                file.append(byte); position = end
            }
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let input = root.appendingPathComponent("fixture.velunebackup"); try file.write(to: input)
            let fetcher = OfflineBackupFetcher()
            let validator = try CoreProfileValidator(directory: root.appendingPathComponent("validation"), fetcher: fetcher)
            let library = try ProfileLibrary(root: root.appendingPathComponent("library"),
                secrets: KeychainProfileSecrets(service: "dev.velune.prototype.backup"), fetcher: SubscriptionDownloader(), validator: validator)
            let original = try await library.importLocal(name: "Device local", content: Data("rules:\n  - MATCH,DIRECT\n".utf8))
            try await library.select(original.id)
            let service = BackupService(library: library)
            let archive = try await service.read(input, password: password)
            let restored = try await service.restore(archive, selecting: Set(archive.profiles.map(\.profileID)), joinCurrentSync: false, expectedBinding: nil)
            guard restored.profileIDs.count == 1, restored.needsPreparation.isEmpty,
                  try await library.selectedProfileID() == original.id,
                  try await library.records().count == 2 else { return "备份恢复或设备选择隔离失败" }
            let exported = try await service.export(selecting: Set(restored.profileIDs), password: password)
            guard try BackupArchive.decode(BackupCipher.open(exported, password: password)).profiles.first?.name == "Interop fixture" else { return "备份再导出内容不一致" }
            let provider = Data("""
            proxy-providers:
              nodes:
                type: http
                url: https://example.invalid/nodes
            proxy-groups:
              - name: Choice
                type: select
                use: [nodes]
            rules:
              - MATCH,Choice
            """.utf8)
            let id = UUID()
            let document = LibrarySyncDocument(schemaVersion: 1, profileID: id, name: "Resource restore", source: .local,
                sourceRevisionID: UUID(), yaml: provider, subscriptionURL: nil, order: 0, collection: NodeCollectionSnapshot(profileID: id))
            let deferred = try await service.restore(BackupArchive(profiles: [document]), selecting: [id], joinCurrentSync: false, expectedBinding: nil)
            guard deferred.needsPreparation == deferred.profileIDs, await fetcher.calls == 0,
                  try await library.content(for: deferred.profileIDs[0]) == provider,
                  try await library.selectedProfileID() == original.id else { return "资源原文恢复触发下载或选择变化" }
            return "独立备份向量、系统解密、批量恢复与离线资源检查通过"
        } catch { return "备份本机探针失败（\(String(reflecting: type(of: error)))）" }
    }
}
