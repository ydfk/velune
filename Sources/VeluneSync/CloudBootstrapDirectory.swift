import CloudKit
import Foundation

public enum CloudSpaceDescriptorCodec {
    public static let recordType = "VeluneSyncSpaceV1"
    public static let zoneID = CKRecordZone.ID(zoneName: "velune.bootstrap.v1", ownerName: CKCurrentUserDefaultName)
    public static let recordID = CKRecord.ID(recordName: "space", zoneID: zoneID)
    private static let fields: Set<String> = ["schema", "container", "account", "space", "key", "proof"]

    public static func record(_ descriptor: SyncSpaceDescriptor, account: SyncAccountIdentity) throws -> CKRecord {
        try descriptor.validate(for: account)
        // 每次创建全新的无 changeTag 记录，不能借用服务端标签覆盖已选出的描述。
        let record = CKRecord(recordType: recordType, recordID: recordID)
        record["schema"] = 1 as CKRecordValue
        record["container"] = descriptor.containerIdentifier as CKRecordValue
        record["account"] = descriptor.accountDigest as CKRecordValue
        record["space"] = descriptor.spaceID.uuidString.lowercased() as CKRecordValue
        record["key"] = descriptor.keyID.uuidString.lowercased() as CKRecordValue
        record["proof"] = descriptor.keyProof as CKRecordValue
        return record
    }
    public static func descriptor(_ record: CKRecord, account: SyncAccountIdentity) throws -> SyncSpaceDescriptor {
        guard record.recordType == recordType, record.recordID == recordID, Set(record.allKeys()) == fields,
              let schema = record["schema"] as? NSNumber else { throw SyncBootstrapError.invalidDescriptor }
        guard schema.doubleValue == 1 else { throw SyncBootstrapError.unsupportedSchema }
        guard let container = record["container"] as? String, container.utf8.count <= 255,
              let digest = record["account"] as? String, digest.utf8.count == 64,
              let proof = record["proof"] as? Data, proof.count == 32 else { throw SyncBootstrapError.invalidDescriptor }
        let descriptor = SyncSpaceDescriptor(schemaVersion: 1, containerIdentifier: container, accountDigest: digest,
            spaceID: try uuid(record["space"]), keyID: try uuid(record["key"]), keyProof: proof)
        try descriptor.validate(for: account)
        return descriptor
    }
    private static func uuid(_ value: (any CKRecordValueProtocol)?) throws -> UUID {
        guard let text = value as? String, text.utf8.count == 36, let id = UUID(uuidString: text),
              text == id.uuidString.lowercased() else { throw SyncBootstrapError.invalidDescriptor }
        return id
    }
}

// 只管理固定的引导记录；不上传配置、不读取密钥、不物理删除空间。
public actor CloudBootstrapDirectory: SyncSpaceDirectory {
    private let container: CKContainer
    public init(container: CKContainer) { self.container = container }

    public func currentAccount() async throws -> SyncAccountIdentity {
        guard try await container.accountStatus() == .available, let identifier = container.containerIdentifier else { throw SyncBootstrapError.invalidAccount }
        let user = try await container.userRecordID()
        return try SyncAccountIdentity(containerIdentifier: identifier, accountRecordName: user.recordName)
    }
    public func descriptor(for account: SyncAccountIdentity) async throws -> SyncSpaceDescriptor? {
        try await verifyAccount(account)
        let record: CKRecord
        do { record = try await container.privateCloudDatabase.record(for: CloudSpaceDescriptorCodec.recordID) }
        catch let error as CKError where error.code == .unknownItem || error.code == .zoneNotFound {
            try await verifyAccount(account)
            return nil
        }
        try await verifyAccount(account)
        return try CloudSpaceDescriptorCodec.descriptor(record, account: account)
    }
    public func createIfAbsent(_ candidate: SyncSpaceDescriptor, account: SyncAccountIdentity) async throws -> SyncSpaceDescriptor {
        try candidate.validate(for: account)
        if let existing = try await descriptor(for: account) { return existing }
        try await verifyAccount(account)
        do {
            _ = try await container.privateCloudDatabase.save(CKRecordZone(zoneID: CloudSpaceDescriptorCodec.zoneID))
            try await verifyAccount(account)
            // 只创建随机新候选资料区，再发布引导记录；已有空间缺区不能由启动流程自动重建。
            _ = try await container.privateCloudDatabase.save(CKRecordZone(zoneID: CloudRecordCodec.zoneID(spaceID: candidate.spaceID)))
            try await verifyAccount(account)
            let record = try CloudSpaceDescriptorCodec.record(candidate, account: account)
            let result = try await container.privateCloudDatabase.modifyRecords(saving: [record], deleting: [],
                savePolicy: .ifServerRecordUnchanged, atomically: true)
            try await verifyAccount(account)
            guard let saved = result.saveResults[record.recordID] else { throw SyncBootstrapError.invalidDescriptor }
            return try CloudSpaceDescriptorCodec.descriptor(saved.get(), account: account)
        } catch {
            // 冲突或响应丢失后重新读取固定记录；绝不使用 allKeys 覆盖竞争胜出的空间。
            let original = error
            try await verifyAccount(account)
            if let winner = try await descriptor(for: account) { return winner }
            throw original
        }
    }
    private func verifyAccount(_ account: SyncAccountIdentity) async throws {
        try Task.checkCancellation()
        guard try await currentAccount() == account else { throw SyncBootstrapError.accountChanged }
        try Task.checkCancellation()
    }
}
