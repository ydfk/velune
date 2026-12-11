import CryptoKit
import Foundation
import Security

public enum BackupCipher {
    public static let headerBytes = 68
    public static let maximumFileBytes = BackupLimits.maximumPlaintextBytes + headerBytes + 16
    static let magic = Data("VELUNEBK".utf8)

    public static func seal(_ plaintext: Data, password: String) throws -> Data {
        var salt = Data(count: 32)
        let status = salt.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, $0.count, $0.baseAddress!) }
        guard status == errSecSuccess else { throw BackupError.storage }
        let nonce = AES.GCM.Nonce()
        return try seal(plaintext, password: password, salt: salt, nonce: Data(nonce))
    }
    // 固定向量仅由模块测试使用，正式入口总是生成独立的盐与 nonce。
    static func seal(_ plaintext: Data, password: String, salt: Data, nonce: Data) throws -> Data {
        guard !plaintext.isEmpty, plaintext.count <= BackupLimits.maximumPlaintextBytes else { throw BackupError.limitExceeded }
        guard salt.count == 32, nonce.count == 12 else { throw BackupError.invalidFile }
        var bytes = try BackupKeyDerivation.passwordBytes(password, creating: true)
        defer { bytes.resetBytes(in: 0..<bytes.count) }
        let key = try BackupKeyDerivation.derive(password: bytes, salt: salt)
        var header = magic
        header.append(contentsOf: [0, 1, 1, 1])
        appendInteger(UInt64(BackupKeyDerivation.iterations), bytes: 4, to: &header)
        header.append(salt); header.append(nonce)
        appendInteger(UInt64(plaintext.count + 16), bytes: 8, to: &header)
        let sealed = try AES.GCM.seal(plaintext, using: key, nonce: AES.GCM.Nonce(data: nonce), authenticating: header)
        try Task.checkCancellation()
        return header + sealed.ciphertext + sealed.tag
    }
    public static func open(_ file: Data, password: String) throws -> Data {
        let header = try validatedHeader(file)
        var bytes = try BackupKeyDerivation.passwordBytes(password, creating: false)
        defer { bytes.resetBytes(in: 0..<bytes.count) }
        let key = try BackupKeyDerivation.derive(password: bytes, salt: Data(header[16..<48]))
        do {
            let box = try AES.GCM.SealedBox(nonce: AES.GCM.Nonce(data: header[48..<60]),
                ciphertext: file.dropFirst(headerBytes).dropLast(16), tag: file.suffix(16))
            let plaintext = try AES.GCM.open(box, using: key, authenticating: header)
            try Task.checkCancellation()
            guard !plaintext.isEmpty else { throw BackupError.invalidFile }
            return plaintext
        } catch is CancellationError { throw CancellationError() }
        catch let error as BackupError { throw error }
        catch { throw BackupError.authenticationFailed }
    }
    static func validatedHeader(_ file: Data) throws -> Data {
        guard file.count >= headerBytes + 17, file.count <= maximumFileBytes, file.prefix(8) == magic else { throw BackupError.invalidFile }
        let header = Data(file.prefix(headerBytes))
        guard header[8] == 0, header[9] == 1, header[10] == 1, header[11] == 1 else { throw BackupError.unsupportedVersion }
        guard integer(header[12..<16]) == UInt64(BackupKeyDerivation.iterations) else { throw BackupError.unsupportedVersion }
        guard integer(header[60..<68]) == UInt64(file.count - headerBytes) else { throw BackupError.invalidFile }
        return header
    }
    private static func appendInteger(_ value: UInt64, bytes: Int, to data: inout Data) {
        for index in (0..<bytes).reversed() { data.append(UInt8(truncatingIfNeeded: value >> (index * 8))) }
    }
    private static func integer(_ bytes: Data.SubSequence) -> UInt64 { bytes.reduce(0) { ($0 << 8) | UInt64($1) } }
}
