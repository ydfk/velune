import CommonCrypto
import CryptoKit
import Foundation

// 密码规则属于文件协议：NFC 后的 UTF-8；不去掉空白，也不改变大小写。
enum BackupKeyDerivation {
    static let iterations: UInt32 = 600_000
    static func passwordBytes(_ password: String, creating: Bool) throws -> Data {
        let normalized = password.precomposedStringWithCanonicalMapping
        let data = Data(normalized.utf8)
        guard !data.isEmpty, data.count <= BackupLimits.maximumPasswordBytes,
              !creating || normalized.count >= BackupLimits.minimumPasswordCharacters else { throw BackupError.invalidPassphrase }
        return data
    }
    static func derive(password: Data, salt: Data) throws -> SymmetricKey {
        guard !password.isEmpty, password.count <= BackupLimits.maximumPasswordBytes, salt.count == 32 else { throw BackupError.invalidPassphrase }
        try Task.checkCancellation()
        var output = [UInt8](repeating: 0, count: 32)
        defer { output.withUnsafeMutableBytes { _ = $0.initializeMemory(as: UInt8.self, repeating: 0) } }
        let status = output.withUnsafeMutableBytes { key in
            password.withUnsafeBytes { bytes in
                salt.withUnsafeBytes { saltBytes in
                    CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2), bytes.baseAddress!.assumingMemoryBound(to: CChar.self), bytes.count,
                        saltBytes.baseAddress!.assumingMemoryBound(to: UInt8.self), saltBytes.count,
                        CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256), iterations,
                        key.baseAddress!.assumingMemoryBound(to: UInt8.self), key.count)
                }
            }
        }
        guard status == kCCSuccess else { throw BackupError.storage }
        try Task.checkCancellation()
        return SymmetricKey(data: output)
    }
}
