import Foundation
import Security

#if os(macOS)
private let fallbackFileLock = NSLock()
#endif

public struct KeychainProfileSecrets: ProfileSecretStoring {
    private let service: String
    private let accessGroup: String?
    #if os(macOS)
    private let fallbackDirectory: URL?
    #endif

    #if os(macOS)
    public init(
        service: String = "dev.velune.profile-sources",
        accessGroup: String? = nil,
        fallbackDirectory: URL? = nil
    ) {
        self.service = service
        self.accessGroup = accessGroup
        self.fallbackDirectory = fallbackDirectory
    }
    #else
    public init(service: String = "dev.velune.profile-sources", accessGroup: String? = nil) {
        self.service = service
        self.accessGroup = accessGroup
    }
    #endif

    public func saveSource(_ url: URL, for id: UUID) throws {
        let encoded = Data(url.absoluteString.utf8)
        guard encoded.count <= 16384 else { throw ProfileLibraryError.invalidSource }
        let status = upsertSource(encoded, for: id, useDataProtection: true)
        if status == errSecSuccess { return }
        #if os(macOS)
        if accessGroup == nil, status == errSecMissingEntitlement {
            // 无 Provisioning Profile 的 Developer ID 构建优先使用 0o600 仅本机用户可读写文件，避免 -34018 与升级后钥匙串弹窗。
            if fallbackDirectory != nil {
                try saveFallbackSource(url, for: id)
                return
            }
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
            if let cached = try? readFallbackSource(for: id) {
                return cached
            }
            let fallback = readSourceData(for: id, useDataProtection: false)
            if fallback.status == errSecSuccess, let encoded = fallback.data,
               let string = String(data: encoded, encoding: .utf8), let url = URL(string: string) {
                if fallbackDirectory != nil {
                    try? saveFallbackSource(url, for: id)
                }
                return url
            }
            if fallback.status == errSecItemNotFound || fallback.status == errSecMissingEntitlement {
                throw ProfileLibraryError.sourceCredentialsMissing
            }
        }
        #endif
        throw ProfileLibraryError.credentialsUnavailable
    }

    public func removeSource(for id: UUID) throws {
        let status = SecItemDelete(query(for: id, useDataProtection: true) as CFDictionary)
        #if os(macOS)
        if accessGroup == nil {
            try? removeFallbackSource(for: id)
            let legacyStatus = SecItemDelete(query(for: id, useDataProtection: false) as CFDictionary)
            if status == errSecMissingEntitlement {
                guard legacyStatus == errSecSuccess || legacyStatus == errSecItemNotFound || legacyStatus == errSecMissingEntitlement else {
                    throw ProfileLibraryError.credentialsUnavailable
                }
                return
            }
        }
        #endif
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw ProfileLibraryError.credentialsUnavailable
        }
    }

    #if os(macOS)
    private var fallbackFileURL: URL? {
        fallbackDirectory?.appendingPathComponent(".subscription-sources.json")
    }

    private func readFallbackMapUnsafe(at fileURL: URL) -> [String: String] {
        guard let data = try? Data(contentsOf: fileURL),
              let map = try? JSONDecoder().decode([String: String].self, from: data) else {
            return [:]
        }
        return map
    }

    private func writeFallbackMapUnsafe(_ map: [String: String], to fileURL: URL) throws {
        let dir = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let encoded = try JSONEncoder().encode(map)
        try encoded.write(to: fileURL, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
    }

    private func saveFallbackSource(_ url: URL, for id: UUID) throws {
        guard let fileURL = fallbackFileURL else { throw ProfileLibraryError.credentialsUnavailable }
        do {
            try fallbackFileLock.withLock {
                var map = readFallbackMapUnsafe(at: fileURL)
                map[id.uuidString] = url.absoluteString
                try writeFallbackMapUnsafe(map, to: fileURL)
            }
        } catch {
            throw ProfileLibraryError.credentialsUnavailable
        }
    }

    private func readFallbackSource(for id: UUID) throws -> URL? {
        guard let fileURL = fallbackFileURL else { return nil }
        return fallbackFileLock.withLock {
            let map = readFallbackMapUnsafe(at: fileURL)
            guard let raw = map[id.uuidString] else { return nil }
            return URL(string: raw)
        }
    }

    private func removeFallbackSource(for id: UUID) throws {
        guard let fileURL = fallbackFileURL else { return }
        try fallbackFileLock.withLock {
            guard FileManager.default.fileExists(atPath: fileURL.path) else { return }
            var map = readFallbackMapUnsafe(at: fileURL)
            guard map.removeValue(forKey: id.uuidString) != nil else { return }
            try writeFallbackMapUnsafe(map, to: fileURL)
        }
    }
    #endif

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
