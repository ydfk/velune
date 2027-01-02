import CryptoKit
import Foundation

// 用将要写进应用的公钥核对完整 DMG，拒绝钥匙串选错账号的产物。
let environment = ProcessInfo.processInfo.environment
guard CommandLine.arguments.count == 2,
      let key = Data(base64Encoded: environment["SPARKLE_PUBLIC_ED_KEY"] ?? ""),
      let signature = Data(base64Encoded: environment["VELUNE_ARCHIVE_SIGNATURE"] ?? "") else {
    exit(2)
}
let verifier = try Curve25519.Signing.PublicKey(rawRepresentation: key)
let file = URL(fileURLWithPath: CommandLine.arguments[1])
let archive = try Data(contentsOf: file, options: .mappedIfSafe)
guard verifier.isValidSignature(signature, for: archive) else {
    FileHandle.standardError.write(Data("Sparkle 公钥与实际 DMG 签名不匹配。\n".utf8))
    exit(1)
}
