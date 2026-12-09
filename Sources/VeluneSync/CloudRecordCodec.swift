import CloudKit
import Darwin
import Foundation

public enum CloudRecordError: Error { case invalidHeader, invalidAsset, oversizedAsset, invalidSystemFields }

public struct ReceivedSyncRecord: Sendable {
    public let encrypted: EncryptedSyncRecord
    public let systemFields: Data
    public var fingerprint: String { SyncRecordCipher.fingerprint(of: encrypted) }
}

public struct PreparedCloudRecord: Sendable {
    public let record: CKRecord
    public let assetURL: URL
}

public enum CloudRecordCodec {
    public static let recordType = "VeluneProfileRevision"
    public static let maximumSystemFieldsBytes = 64 * 1024
    private static let fields: Set<String> = ["schema", "space", "profile", "revision", "key", "parent", "tombstone", "payload", "clock"]

    public static func zoneID(spaceID: UUID) -> CKRecordZone.ID {
        CKRecordZone.ID(zoneName: "velune.v1." + spaceID.uuidString.lowercased(), ownerName: CKCurrentUserDefaultName)
    }
    public static func recordID(version: SyncRecordVersion, spaceID: UUID) -> CKRecord.ID {
        CKRecord.ID(recordName: version.storageKey, zoneID: zoneID(spaceID: spaceID))
    }

    // 文件只含密文，必须保留至保存请求完成；调用者负责清理自己创建的资产。
    public static func prepare(_ encrypted: EncryptedSyncRecord, directory: URL) throws -> PreparedCloudRecord {
        guard encrypted.isValid else { throw CloudRecordError.invalidHeader }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let values = try directory.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard values.isDirectory == true, values.isSymbolicLink != true else { throw CloudRecordError.invalidAsset }
        var excluded = directory, flags = URLResourceValues(); flags.isExcludedFromBackup = true
        try excluded.setResourceValues(flags)
        let file = directory.appendingPathComponent(UUID().uuidString + ".cipher")
        #if os(iOS) || os(tvOS)
        try encrypted.sealedBytes.write(to: file, options: [.withoutOverwriting, .completeFileProtectionUntilFirstUserAuthentication])
        #else
        try encrypted.sealedBytes.write(to: file, options: .withoutOverwriting)
        #endif
        do { try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path) }
        catch { try? FileManager.default.removeItem(at: file); throw error }
        let record = CKRecord(recordType: recordType, recordID: recordID(version: encrypted.version, spaceID: encrypted.spaceID))
        record["schema"] = encrypted.schemaVersion as CKRecordValue
        record["space"] = encrypted.spaceID.uuidString.lowercased() as CKRecordValue
        record["profile"] = encrypted.version.profileID.uuidString.lowercased() as CKRecordValue
        record["revision"] = encrypted.version.revisionID.uuidString.lowercased() as CKRecordValue
        record["key"] = encrypted.keyID.uuidString.lowercased() as CKRecordValue
        record["parent"] = encrypted.parentRevisionID?.uuidString.lowercased() as CKRecordValue?
        record["tombstone"] = (encrypted.deleted ? 1 : 0) as CKRecordValue
        record["payload"] = CKAsset(fileURL: file)
        if let clock = encrypted.clock { record["clock"] = try clock.encoded() as CKRecordValue }
        return PreparedCloudRecord(record: record, assetURL: file)
    }

    public static func receive(_ record: CKRecord, spaceID: UUID) throws -> ReceivedSyncRecord {
        guard record.recordType == recordType, record.recordID.zoneID == zoneID(spaceID: spaceID),
              Set(record.allKeys()).isSubset(of: fields),
              let schema = record["schema"] as? NSNumber, [1.0, 2.0].contains(schema.doubleValue),
              try uuid(record["space"]) == spaceID,
              let tombstone = record["tombstone"] as? NSNumber, [0.0, 1.0].contains(tombstone.doubleValue) else { throw CloudRecordError.invalidHeader }
        let version = SyncRecordVersion(profileID: try uuid(record["profile"]), revisionID: try uuid(record["revision"]))
        guard record.recordID == recordID(version: version, spaceID: spaceID) else { throw CloudRecordError.invalidHeader }
        let parent = try record["parent"].map { try uuid($0) }
        guard parent != version.revisionID, let asset = record["payload"] as? CKAsset, let url = asset.fileURL else { throw CloudRecordError.invalidAsset }
        let clock: SyncCausalClock?
        if schema.intValue == 2 {
            guard let data = record["clock"] as? Data else { throw CloudRecordError.invalidHeader }
            clock = try SyncCausalClock.decode(data)
        } else {
            guard record["clock"] == nil else { throw CloudRecordError.invalidHeader }
            clock = nil
        }
        let encrypted = EncryptedSyncRecord(schemaVersion: schema.intValue, spaceID: spaceID, keyID: try uuid(record["key"]),
            version: version, parentRevisionID: parent, deleted: tombstone.intValue == 1, sealedBytes: try readAsset(url), clock: clock)
        guard encrypted.isValid else { throw CloudRecordError.invalidAsset }
        return ReceivedSyncRecord(encrypted: encrypted, systemFields: try encodeSystemFields(record))
    }

    public static func encodeSystemFields(_ record: CKRecord) throws -> Data {
        let archive = NSKeyedArchiver(requiringSecureCoding: true)
        record.encodeSystemFields(with: archive); archive.finishEncoding()
        guard archive.encodedData.count <= maximumSystemFieldsBytes else { throw CloudRecordError.invalidSystemFields }
        return archive.encodedData
    }
    public static func restoreSystemFields(_ data: Data) throws -> CKRecord {
        guard !data.isEmpty, data.count <= maximumSystemFieldsBytes else { throw CloudRecordError.invalidSystemFields }
        let archive = try NSKeyedUnarchiver(forReadingFrom: data); archive.requiresSecureCoding = true
        archive.decodingFailurePolicy = .setErrorAndReturn
        defer { archive.finishDecoding() }
        guard let record = CKRecord(coder: archive) else { throw CloudRecordError.invalidSystemFields }
        return record
    }
    private static func uuid(_ value: (any CKRecordValueProtocol)?) throws -> UUID {
        guard let text = value as? String, text.utf8.count == 36, let id = UUID(uuidString: text),
              text == id.uuidString.lowercased() else { throw CloudRecordError.invalidHeader }
        return id
    }
    private static func readAsset(_ url: URL) throws -> Data {
        guard url.isFileURL else { throw CloudRecordError.invalidAsset }
        let descriptor = url.path.withCString { Darwin.open($0, O_RDONLY | O_NOFOLLOW | O_NONBLOCK) }
        guard descriptor >= 0 else { throw CloudRecordError.invalidAsset }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        var status = stat()
        guard fstat(descriptor, &status) == 0, status.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG), status.st_size >= 28 else { throw CloudRecordError.invalidAsset }
        let maximum = SyncRecordCipher.maximumDocumentBytes + 28
        guard status.st_size <= maximum else { throw CloudRecordError.oversizedAsset }
        let bytes = try handle.read(upToCount: maximum + 1) ?? Data()
        guard bytes.count <= maximum else { throw CloudRecordError.oversizedAsset }
        return bytes
    }
}

extension SyncRecordVersion {
    var storageKey: String { profileID.uuidString.lowercased() + "." + revisionID.uuidString.lowercased() }
}
