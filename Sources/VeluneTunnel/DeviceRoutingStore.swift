import Foundation

public enum RoutingPersistence: String, Codable, Sendable { case saved, unavailable }

public struct RoutingRestoration: Codable, Equatable, Sendable {
    public let restoredChoices: Int
    public let unavailableChoices: Int
    public let modeUnavailable: Bool
    public let storageUnavailable: Bool
    public let preselection: PreselectionRestoration?

    public init(restoredChoices: Int = 0, unavailableChoices: Int = 0,
                modeUnavailable: Bool = false, storageUnavailable: Bool = false,
                preselection: PreselectionRestoration? = nil) {
        self.restoredChoices = restoredChoices; self.unavailableChoices = unavailableChoices
        self.modeUnavailable = modeUnavailable; self.storageUnavailable = storageUnavailable
        self.preselection = preselection
    }
    public var notice: String? {
        if storageUnavailable { return "本机选择记录无法确认，请检查当前节点；重新连接后可能无法恢复本次选择。" }
        if preselection?.stale == true { return "启动时有离线预选因准备版本变化而未应用，可在断开后检查。" }
        if (preselection?.remainingChoices ?? 0) > 0 { return "启动时部分离线预选未应用，请检查当前节点与预选记录。" }
        if modeUnavailable || unavailableChoices > 0 { return "部分本机选择已无法恢复，请检查当前模式与节点。" }
        return nil
    }
}

public struct DeviceRoutingPreferences: Codable, Equatable, Sendable {
    public var mode: ProxyMode?
    public var choices: [String: String]
    public init(mode: ProxyMode? = nil, choices: [String: String] = [:]) { self.mode = mode; self.choices = choices }
    var isValid: Bool {
        choices.count <= 1024 && choices.allSatisfy { CoreControlRequest(.select, group: $0.key, node: $0.value).isValid }
    }
}

public enum DeviceRoutingStoreError: Error { case invalidRecord, oversizedRecord, coordinationUnavailable, staleIntent }

struct DeviceRoutingState: Equatable {
    var preferences = DeviceRoutingPreferences()
    var pending: PendingRoutingIntent?
}

// 所有写入均持有同一普通文件锁；宿主只排队意图，扩展只更新已确认选择及消费结果。
public struct DeviceRoutingStore: Sendable {
    public static let maximumBytes = 2 * 1024 * 1024
    private let directory: URL
    private struct Record: Codable {
        let schemaVersion: Int
        let profileID: UUID
        let preferences: DeviceRoutingPreferences
        let pending: PendingRoutingIntent?
    }

    public init(container: URL) { directory = container.appendingPathComponent("device-routing", isDirectory: true) }

    public func read(profileID: UUID) throws -> DeviceRoutingPreferences? { try readState(profileID)?.preferences }
    public func pendingIntent(profileID: UUID) throws -> PendingRoutingIntent? { try readState(profileID)?.pending }

    public func save(_ preferences: DeviceRoutingPreferences, profileID: UUID) throws {
        try transaction(profileID: profileID) { $0.preferences = preferences }
    }

    public func queue(profileID: UUID, preparation: RoutingPreparationIdentity, group: String, choice: RoutingNodeChoice) throws -> PendingRoutingIntent {
        try transaction(profileID: profileID) { state in
            if let pending = state.pending, pending.preparation != preparation { throw DeviceRoutingStoreError.staleIntent }
            var pending = state.pending ?? PendingRoutingIntent(preparation: preparation)
            pending.id = UUID(); pending.selections[group] = choice
            state.pending = pending
            return pending
        }
    }

    public func queueMode(profileID: UUID, preparation: RoutingPreparationIdentity, mode: ProxyMode) throws -> PendingRoutingIntent {
        try transaction(profileID: profileID) { state in
            if let pending = state.pending, pending.preparation != preparation { throw DeviceRoutingStoreError.staleIntent }
            var pending = state.pending ?? PendingRoutingIntent(preparation: preparation)
            pending.id = UUID(); pending.mode = mode; state.pending = pending
            return pending
        }
    }

    public func clearPending(profileID: UUID, expectedID: UUID) throws {
        try transaction(profileID: profileID) { state in
            guard state.pending?.id == expectedID else { throw DeviceRoutingStoreError.staleIntent }
            state.pending = nil
        }
    }

    func transaction<T>(profileID: UUID, _ action: (inout DeviceRoutingState) throws -> T) throws -> T {
        try createDirectory()
        return try RoutingFileLock.withExclusiveAccess(at: directory.appendingPathComponent(".coordination.lock")) {
            let original = try readState(profileID) ?? DeviceRoutingState()
            var changed = original
            let result = try action(&changed)
            guard changed.preferences.isValid, changed.pending?.isValid != false else { throw DeviceRoutingStoreError.invalidRecord }
            if changed != original {
                let content = try JSONEncoder().encode(Record(schemaVersion: 2, profileID: profileID,
                    preferences: changed.preferences, pending: changed.pending))
                guard content.count <= Self.maximumBytes else { throw DeviceRoutingStoreError.oversizedRecord }
                try write(content, to: path(profileID))
            }
            return result
        }
    }

    private func readState(_ id: UUID) throws -> DeviceRoutingState? {
        let file = path(id)
        let values: URLResourceValues
        do {
            try verifyDirectory()
            values = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile { return nil }
        guard values.isRegularFile == true, values.isSymbolicLink != true else { throw DeviceRoutingStoreError.invalidRecord }
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        let content = try handle.read(upToCount: Self.maximumBytes + 1) ?? Data()
        guard content.count <= Self.maximumBytes else { throw DeviceRoutingStoreError.oversizedRecord }
        let record = try JSONDecoder().decode(Record.self, from: content)
        guard [1, 2].contains(record.schemaVersion), record.profileID == id, record.preferences.isValid,
              (record.schemaVersion != 1 || record.pending == nil), record.pending?.isValid != false else {
            throw DeviceRoutingStoreError.invalidRecord
        }
        return DeviceRoutingState(preferences: record.preferences, pending: record.pending)
    }

    private func path(_ id: UUID) -> URL { directory.appendingPathComponent(id.uuidString + ".json") }
    private func createDirectory() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try verifyDirectory()
        var excluded = directory, values = URLResourceValues()
        values.isExcludedFromBackup = true
        try excluded.setResourceValues(values)
    }
    private func verifyDirectory() throws {
        let values = try directory.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard values.isDirectory == true, values.isSymbolicLink != true else { throw DeviceRoutingStoreError.invalidRecord }
    }
    private func write(_ content: Data, to destination: URL) throws {
        #if os(iOS) || os(tvOS)
        try content.write(to: destination, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        #else
        try content.write(to: destination, options: .atomic)
        #endif
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destination.path)
    }
}
