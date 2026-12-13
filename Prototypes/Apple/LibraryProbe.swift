import Foundation

enum LibraryProbe {
    static func run() async -> String {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("velune-library-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        do {
            let validator = try CoreProfileValidator(directory: directory.appendingPathComponent("validation"))
            let library = try ProfileLibrary(
                root: directory.appendingPathComponent("library"),
                secrets: KeychainProfileSecrets(service: "dev.velune.prototype.library"),
                fetcher: SubscriptionDownloader(), validator: validator
            )
            let yaml = Data("mode: rule\nrules:\n  - MATCH,DIRECT\n".utf8)
            let first = try await library.importLocal(name: "本地验证", content: yaml)
            let copy = try await library.duplicateAsLocal(first.id, name: "本地副本")
            try await library.select(copy.id)
            _ = try await library.editLocal(copy.id, content: Data("mode: direct\nrules: []\n".utf8))
            guard try await library.records().count == 2,
                  try await library.selectedProfileID() == copy.id,
                  try await library.content(for: first.id) == yaml else { return "配置资料不一致" }
            _ = try await library.remove(first.id)
            _ = try await library.remove(copy.id)
            try await YAMLExportProbe.verify(library: library)
            try await SubscriptionLinkProbe.verify()
            try await NodeURIProbe.verify()
            return "实际内核校验、资料操作、原文导出和订阅链接/二维码/Transferable 与节点 URI 往返通过"
        } catch {
            return "配置资料库验证失败"
        }
    }
}
