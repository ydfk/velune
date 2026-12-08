import CryptoKit
import Foundation

let status = VeluneProbePacketStack()
guard status == 0 else {
    fatalError("公开接口协议栈启停失败：\(status)")
}
let key = SymmetricKey(size: .bits256)
let keyID = UUID()
let original = ProfileRevision(profileID: UUID(), yaml: Data("velune local probe".utf8))
let encrypted = try ProfileCipher.seal(original, key: key, keyID: keyID)
let restored = try ProfileCipher.open(encrypted, key: key, keyID: keyID)
guard restored == original else {
    fatalError("认证加密往返失败")
}
print("PASS: Swift → C → Go → unmodified Mihomo packet stack")
print("PASS: authenticated profile encryption round-trip")
