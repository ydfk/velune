import CryptoKit
import Foundation
import Security

public enum SyncKeychainError: Error { case locked, unavailable(OSStatus), invalidKey }

public struct SyncKeyAttributes: Sendable {
    public let synchronizable: Bool
    public let afterFirstUnlock: Bool
    public let configuredGroupMatches: Bool
}

// 生产调用者必须配置与签名能力相符的公共访问组；nil 仅使用当前 App 的默认组。
public actor KeychainSyncKeyVault: SyncKeyVault {
    private let service: String
    private let accessGroup: String?
    public init(service: String = "dev.velune.sync-keys.v1", accessGroup: String? = nil) {
        self.service = service; self.accessGroup = accessGroup
    }
    public func key(for reference: SyncKeyReference) throws -> SymmetricKey? {
        var query = query(reference)
        query[kSecReturnData as String] = true; query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        try check(status)
        guard let data = result as? Data, data.count == 32 else { throw SyncKeychainError.invalidKey }
        return SymmetricKey(data: data)
    }
    public func addKey(_ key: SymmetricKey, for reference: SyncKeyReference) throws {
        guard key.bitCount == 256 else { throw SyncKeychainError.invalidKey }
        var insertion = query(reference)
        insertion[kSecValueData as String] = key.withUnsafeBytes { Data($0) }
        insertion[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        let status = SecItemAdd(insertion as CFDictionary, nil)
        if status == errSecDuplicateItem {
            guard let existing = try self.key(for: reference) else { throw SyncKeychainError.invalidKey }
            let challenge = Data("velune.key.compare.v1|\(reference.accountName)".utf8)
            let proof = HMAC<SHA256>.authenticationCode(for: challenge, using: key)
            guard HMAC<SHA256>.isValidAuthenticationCode(proof, authenticating: challenge, using: existing) else { throw SyncBootstrapError.keyMismatch }
            return
        }
        try check(status)
    }
    // 删除可同步项目会影响其同步副本；仅供明确的密钥删除操作或合成测试清理。
    public func deleteKey(for reference: SyncKeyReference) throws {
        let status = SecItemDelete(query(reference) as CFDictionary)
        if status != errSecItemNotFound { try check(status) }
    }
    public func attributes(for reference: SyncKeyReference) throws -> SyncKeyAttributes? {
        var query = query(reference)
        query[kSecReturnAttributes as String] = true; query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        try check(status)
        guard let values = result as? [String: Any] else { throw SyncKeychainError.invalidKey }
        return SyncKeyAttributes(synchronizable: (values[kSecAttrSynchronizable as String] as? NSNumber)?.boolValue == true,
            afterFirstUnlock: (values[kSecAttrAccessible as String] as? String) == (kSecAttrAccessibleAfterFirstUnlock as String),
            configuredGroupMatches: accessGroup == nil || values[kSecAttrAccessGroup as String] as? String == accessGroup)
    }
    private func query(_ reference: SyncKeyReference) -> [String: Any] {
        var query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service, kSecAttrAccount as String: reference.accountName,
            kSecAttrSynchronizable as String: true, kSecUseDataProtectionKeychain as String: true]
        if let accessGroup { query[kSecAttrAccessGroup as String] = accessGroup }
        return query
    }
    private func check(_ status: OSStatus) throws {
        if status == errSecInteractionNotAllowed { throw SyncKeychainError.locked }
        guard status == errSecSuccess else { throw SyncKeychainError.unavailable(status) }
    }
}
