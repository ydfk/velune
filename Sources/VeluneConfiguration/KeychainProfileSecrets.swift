import Foundation
import Security

public struct KeychainProfileSecrets: ProfileSecretStoring {
    private let service: String
    private let accessGroup: String?

    public init(service: String = "dev.velune.profile-sources", accessGroup: String? = nil) {
        self.service = service
        self.accessGroup = accessGroup
    }

    public func saveSource(_ url: URL, for id: UUID) throws {
        let encoded = Data(url.absoluteString.utf8)
        guard encoded.count <= 16384 else { throw ProfileLibraryError.invalidSource }
        let query = query(for: id)
        let status = SecItemUpdate(query as CFDictionary, [kSecValueData as String: encoded] as CFDictionary)
        if status == errSecSuccess { return }
        guard status == errSecItemNotFound else { throw ProfileLibraryError.credentialsUnavailable }
        var insertion = query
        insertion[kSecValueData as String] = encoded
        insertion[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        guard SecItemAdd(insertion as CFDictionary, nil) == errSecSuccess else {
            throw ProfileLibraryError.credentialsUnavailable
        }
    }

    public func source(for id: UUID) throws -> URL {
        var lookup = query(for: id)
        lookup[kSecReturnData as String] = true
        lookup[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        guard SecItemCopyMatching(lookup as CFDictionary, &result) == errSecSuccess,
              let encoded = result as? Data, let string = String(data: encoded, encoding: .utf8),
              let url = URL(string: string) else { throw ProfileLibraryError.credentialsUnavailable }
        return url
    }

    public func removeSource(for id: UUID) throws {
        let status = SecItemDelete(query(for: id) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw ProfileLibraryError.credentialsUnavailable
        }
    }

    private func query(for id: UUID) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: id.uuidString,
            kSecAttrSynchronizable as String: false,
            kSecUseDataProtectionKeychain as String: true
        ]
        if let accessGroup { query[kSecAttrAccessGroup as String] = accessGroup }
        return query
    }
}
