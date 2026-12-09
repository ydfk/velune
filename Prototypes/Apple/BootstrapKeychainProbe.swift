import CryptoKit
import Foundation

private enum BootstrapProbeError: Error { case invalidResult, wrongKeyWasAccepted }
private actor BootstrapProbeDirectory: SyncSpaceDirectory {
    let account: SyncAccountIdentity
    let selected: SyncSpaceDescriptor
    init(account: SyncAccountIdentity, descriptor: SyncSpaceDescriptor) { self.account = account; selected = descriptor }
    func currentAccount() -> SyncAccountIdentity { account }
    func descriptor(for account: SyncAccountIdentity) throws -> SyncSpaceDescriptor? {
        guard account == self.account else { throw SyncBootstrapError.accountChanged }
        return selected
    }
    func createIfAbsent(_ candidate: SyncSpaceDescriptor, account: SyncAccountIdentity) throws -> SyncSpaceDescriptor {
        guard account == self.account else { throw SyncBootstrapError.accountChanged }
        return selected
    }
}

// 只访问随机 service 下的合成密钥；不创建 CKContainer，不读取真实账号，也不验证跨设备同步。
enum BootstrapKeychainProbe {
    static func run() async -> String {
        do {
            let account = try SyncAccountIdentity(containerIdentifier: "iCloud.dev.velune.prototype", accountRecordName: "synthetic-keychain-bootstrap-owner")
            let key = SymmetricKey(size: .bits256), descriptor = try SyncSpaceDescriptor.create(account: account, key: key)
            let reference = try descriptor.reference(account: account)
            let service = "dev.velune.prototype.sync-key-probe." + UUID().uuidString
            let vault = KeychainSyncKeyVault(service: service)
            let directory = BootstrapProbeDirectory(account: account, descriptor: descriptor)
            let coordinator = SyncBootstrapCoordinator(directory: directory, vault: vault)
            let result: String
            do {
                guard case .waitingForKey(_, let waiting) = try await coordinator.inspect(), waiting == descriptor else { throw BootstrapProbeError.invalidResult }
                try await vault.addKey(key, for: reference)
                try await vault.addKey(key, for: reference)
                guard let attributes = try await vault.attributes(for: reference), attributes.synchronizable,
                      attributes.afterFirstUnlock, attributes.configuredGroupMatches else { throw BootstrapProbeError.invalidResult }
                guard case .ready(let opened) = try await coordinator.inspect() else { throw BootstrapProbeError.invalidResult }
                try descriptor.verify(key: opened.key, account: account)
                let reopened = KeychainSyncKeyVault(service: service)
                guard let restored = try await reopened.key(for: reference) else { throw BootstrapProbeError.invalidResult }
                try descriptor.verify(key: restored, account: account)
                do {
                    try await reopened.addKey(SymmetricKey(size: .bits256), for: reference)
                    throw BootstrapProbeError.wrongKeyWasAccepted
                } catch SyncBootstrapError.keyMismatch {}
                guard let preserved = try await vault.key(for: reference) else { throw BootstrapProbeError.invalidResult }
                try descriptor.verify(key: preserved, account: account)
                let other = try SyncAccountIdentity(containerIdentifier: account.containerIdentifier, accountRecordName: "synthetic-other-owner")
                let otherReference = SyncKeyReference(account: other, spaceID: descriptor.spaceID, keyID: descriptor.keyID)
                guard try await vault.key(for: otherReference) == nil else { throw BootstrapProbeError.invalidResult }
                let record = try CloudSpaceDescriptorCodec.record(descriptor, account: account)
                guard try CloudSpaceDescriptorCodec.descriptor(record, account: account) == descriptor else { throw BootstrapProbeError.invalidResult }
                result = "可同步钥匙串属性、密钥保护与晚到引导通过"
            } catch SyncKeychainError.unavailable(let status) {
                result = "同步密钥钥匙串访问失败（状态 \(status)）"
            } catch { result = "同步密钥引导探针失败（\(String(reflecting: type(of: error)))）" }
            do {
                try await vault.deleteKey(for: reference)
                guard try await vault.key(for: reference) == nil else { return result + "；合成密钥清理未完成" }
            } catch { return result + "；合成密钥清理失败" }
            return result
        } catch { return "同步密钥引导合成准备失败" }
    }
}
