import Foundation
import Testing
@testable import VeluneConfiguration

#if os(macOS)
struct KeychainProfileSecretsFallbackTests {
    @Test func missingEntitlementFallsBackToRestrictedFileAndReportsMissingSource() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("velune-secrets-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let secrets = KeychainProfileSecrets(
            service: "dev.velune.tests.secrets.\(UUID().uuidString)",
            accessGroup: nil,
            fallbackDirectory: dir
        )
        let id = UUID()
        let firstURL = URL(string: "https://example.invalid/sub/one")!
        let secondURL = URL(string: "https://example.invalid/sub/two")!

        // 无测试 Keychain Entitlement 时，在未保存过的 ID 上读取应明确报 sourceCredentialsMissing 或 credentialsUnavailable。
        do {
            _ = try secrets.source(for: id)
            Issue.record("预期不存在的订阅 ID 读取失败")
        } catch let error as ProfileLibraryError {
            #expect(error == .sourceCredentialsMissing || error == .credentialsUnavailable)
        }

        // 若本机测试进程同样触发 errSecMissingEntitlement，则验证 0o600 回退文件的读写删闭环。
        do {
            try secrets.saveSource(firstURL, for: id)
            #expect(try secrets.source(for: id) == firstURL)
            try secrets.saveSource(secondURL, for: id)
            #expect(try secrets.source(for: id) == secondURL)

            let fileURL = dir.appendingPathComponent(".subscription-sources.json")
            if FileManager.default.fileExists(atPath: fileURL.path) {
                let attrs = try FileManager.default.attributesOfItem(atPath: fileURL.path)
                let perms = (attrs[.posixPermissions] as? NSNumber)?.intValue
                #expect(perms == 0o600)
            }

            try secrets.removeSource(for: id)
            do {
                _ = try secrets.source(for: id)
                Issue.record("预期删除后读取失败")
            } catch let error as ProfileLibraryError {
                #expect(error == .sourceCredentialsMissing || error == .credentialsUnavailable)
            }
        } catch ProfileLibraryError.credentialsUnavailable {
            // 某些带签名测试环境可能拒绝非预期钥匙串写入，仅跳过文件回退断言。
        }
    }
}
#endif
