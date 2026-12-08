import Foundation

public enum RoutingPersistence: String, Codable, Sendable { case saved, unavailable }

public struct RoutingRestoration: Codable, Equatable, Sendable {
    public let restoredChoices: Int
    public let unavailableChoices: Int
    public let modeUnavailable: Bool
    public let storageUnavailable: Bool

    public init(restoredChoices: Int = 0, unavailableChoices: Int = 0,
                modeUnavailable: Bool = false, storageUnavailable: Bool = false) {
        self.restoredChoices = restoredChoices; self.unavailableChoices = unavailableChoices
        self.modeUnavailable = modeUnavailable; self.storageUnavailable = storageUnavailable
    }

    public var notice: String? {
        if storageUnavailable { return "无法读取本机选择记录，本次使用配置默认值。" }
        if modeUnavailable || unavailableChoices > 0 {
            return "部分本机选择已无法恢复，请检查当前模式与节点。"
        }
        return nil
    }
}

public struct DeviceRoutingPreferences: Codable, Equatable, Sendable {
    public var mode: ProxyMode?
    public var choices: [String: String]

    public init(mode: ProxyMode? = nil, choices: [String: String] = [:]) {
        self.mode = mode; self.choices = choices
    }

    fileprivate var isValid: Bool {
        choices.count <= 1024 && choices.allSatisfy {
            CoreControlRequest(.select, group: $0.key, node: $0.value).isValid
        }
    }
}

public enum DeviceRoutingStoreError: Error { case invalidRecord, oversizedRecord }

// 仅扩展写入，每份配置独立文件；不进入配置同步载荷或不可变运行快照。
public struct DeviceRoutingStore: Sendable {
    public static let maximumBytes = 1024 * 1024
    private let directory: URL

    private struct Record: Codable {
        let schemaVersion: Int
        let profileID: UUID
        let preferences: DeviceRoutingPreferences
    }

    public init(container: URL) {
        directory = container.appendingPathComponent("device-routing", isDirectory: true)
    }

    public func read(profileID: UUID) throws -> DeviceRoutingPreferences? {
        let file = path(profileID)
        let values: URLResourceValues
        do {
            try verifyDirectory()
            values = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return nil
        }
        guard values.isRegularFile == true, values.isSymbolicLink != true else { throw DeviceRoutingStoreError.invalidRecord }
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        let content = try handle.read(upToCount: Self.maximumBytes + 1) ?? Data()
        guard content.count <= Self.maximumBytes else { throw DeviceRoutingStoreError.oversizedRecord }
        let record = try JSONDecoder().decode(Record.self, from: content)
        guard record.schemaVersion == 1, record.profileID == profileID, record.preferences.isValid else {
            throw DeviceRoutingStoreError.invalidRecord
        }
        return record.preferences
    }

    public func save(_ preferences: DeviceRoutingPreferences, profileID: UUID) throws {
        guard preferences.isValid else { throw DeviceRoutingStoreError.invalidRecord }
        let content = try JSONEncoder().encode(Record(schemaVersion: 1, profileID: profileID, preferences: preferences))
        guard content.count <= Self.maximumBytes else { throw DeviceRoutingStoreError.oversizedRecord }
        let manager = FileManager.default
        try manager.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try verifyDirectory()
        var excludedDirectory = directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try excludedDirectory.setResourceValues(values)
        let destination = path(profileID)
        #if os(iOS) || os(tvOS)
        try content.write(to: destination, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        #else
        try content.write(to: destination, options: .atomic)
        #endif
        try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destination.path)
    }

    private func path(_ id: UUID) -> URL { directory.appendingPathComponent(id.uuidString + ".json") }

    private func verifyDirectory() throws {
        let values = try directory.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard values.isDirectory == true, values.isSymbolicLink != true else { throw DeviceRoutingStoreError.invalidRecord }
    }
}
