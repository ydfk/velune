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
        let status = upsertSource(encoded, for: id, useDataProtection: true)
        if status == errSecSuccess { return }
        #if os(macOS)
        if accessGroup == nil, status == errSecMissingEntitlement {
            guard upsertSource(encoded, for: id, useDataProtection: false) == errSecSuccess else {
                throw ProfileLibraryError.credentialsUnavailable
            }
            return
        }
        #endif
        throw ProfileLibraryError.credentialsUnavailable
    }

    public func source(for id: UUID) throws -> URL {
        let outcome = readSourceData(for: id, useDataProtection: true)
        if outcome.status == errSecSuccess, let encoded = outcome.data,
           let string = String(data: encoded, encoding: .utf8), let url = URL(string: string) {
            return url
        }
        #if os(macOS)
        if accessGroup == nil, outcome.status == errSecMissingEntitlement || outcome.status == errSecItemNotFound {
            let fallback = readSourceData(for: id, useDataProtection: false)
            if fallback.status == errSecSuccess, let encoded = fallback.data,
               let string = String(data: encoded, encoding: .utf8), let url = URL(string: string) {
                return url
            }
        }
        #endif
        throw ProfileLibraryError.credentialsUnavailable
    }

    public func removeSource(for id: UUID) throws {
        let status = SecItemDelete(query(for: id, useDataProtection: true) as CFDictionary)
        #if os(macOS)
        if accessGroup == nil, status == errSecMissingEntitlement {
            let fallbackStatus = SecItemDelete(query(for: id, useDataProtection: false) as CFDictionary)
            guard fallbackStatus == errSecSuccess || fallbackStatus == errSecItemNotFound else {
                throw ProfileLibraryError.credentialsUnavailable
            }
            return
        }
        #endif
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw ProfileLibraryError.credentialsUnavailable
        }
        #if os(macOS)
        if accessGroup == nil {
            _ = SecItemDelete(query(for: id, useDataProtection: false) as CFDictionary)
        }
        #endif
    }

    private func upsertSource(_ encoded: Data, for id: UUID, useDataProtection: Bool) -> OSStatus {
        let baseQuery = query(for: id, useDataProtection: useDataProtection)
        let status = SecItemUpdate(baseQuery as CFDictionary, [kSecValueData as String: encoded] as CFDictionary)
        if status == errSecSuccess { return errSecSuccess }
        guard status == errSecItemNotFound else { return status }
        var insertion = baseQuery
        insertion[kSecValueData as String] = encoded
        if useDataProtection {
            insertion[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        }
        return SecItemAdd(insertion as CFDictionary, nil)
    }

    private func readSourceData(for id: UUID, useDataProtection: Bool) -> (status: OSStatus, data: Data?) {
        var lookup = query(for: id, useDataProtection: useDataProtection)
        lookup[kSecReturnData as String] = true
        lookup[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(lookup as CFDictionary, &result)
        return (status, result as? Data)
    }

    private func query(for id: UUID, useDataProtection: Bool) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: id.uuidString
        ]
        if useDataProtection {
            query[kSecAttrSynchronizable as String] = false
            query[kSecUseDataProtectionKeychain as String] = true
        }
        if let accessGroup { query[kSecAttrAccessGroup as String] = accessGroup }
        return query
    }
}
