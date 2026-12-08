import Foundation

enum KeychainProbe {
    static func run() -> String {
        let secrets = KeychainProfileSecrets(service: "dev.velune.prototype.ephemeral-" + UUID().uuidString)
        let identifier = UUID()
        let synthetic = URL(string: "https://fixture.invalid/synthetic-keychain-probe")!
        defer { try? secrets.removeSource(for: identifier) }
        do {
            try secrets.saveSource(synthetic, for: identifier)
            guard try secrets.source(for: identifier) == synthetic else { return "钥匙串内容不一致" }
            try secrets.removeSource(for: identifier)
            return "合成来源的保存、读取与删除通过"
        } catch {
            return "钥匙串访问未通过，请检查签名能力"
        }
    }
}
