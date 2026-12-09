import CryptoKit
import Foundation

// 检查已有空间不会生成密钥；只有显式 create 才允许提出新的空间候选。
public actor SyncBootstrapCoordinator {
    private let directory: any SyncSpaceDirectory
    private let vault: any SyncKeyVault
    private var generation: UInt64 = 0
    public init(directory: any SyncSpaceDirectory, vault: any SyncKeyVault) { self.directory = directory; self.vault = vault }
    public func invalidate() { generation &+= 1 }

    public func inspect() async throws -> SyncBootstrapResult {
        generation &+= 1; let token = generation
        let account = try await directory.currentAccount()
        let descriptor = try await directory.descriptor(for: account)
        try check(token)
        guard let descriptor else {
            try await confirmAccount(account, token: token)
            return .unconfigured(account)
        }
        return try await resolve(descriptor, account: account, token: token)
    }

    public func create() async throws -> SyncBootstrapResult {
        generation &+= 1; let token = generation
        let account = try await directory.currentAccount()
        if let existing = try await directory.descriptor(for: account) {
            return try await resolve(existing, account: account, token: token)
        }
        try await confirmAccount(account, token: token)
        let key = SymmetricKey(size: .bits256)
        let candidate = try SyncSpaceDescriptor.create(account: account, key: key)
        try await vault.addKey(key, for: candidate.reference(account: account))
        try await confirmAccount(account, token: token)
        // 先保存可恢复密钥，再竞争固定云端记录；失败或竞争落败均不删除任何既有密钥。
        let elected = try await directory.createIfAbsent(candidate, account: account)
        try check(token)
        return try await resolve(elected, account: account, token: token)
    }

    private func resolve(_ descriptor: SyncSpaceDescriptor, account: SyncAccountIdentity, token: UInt64) async throws -> SyncBootstrapResult {
        try check(token)
        let reference = try descriptor.reference(account: account)
        let key = try await vault.key(for: reference)
        try await confirmAccount(account, token: token)
        guard let key else { return .waitingForKey(account, descriptor) }
        try descriptor.verify(key: key, account: account)
        return .ready(OpenedSyncSpace(account: account, descriptor: descriptor, key: key))
    }
    private func confirmAccount(_ account: SyncAccountIdentity, token: UInt64) async throws {
        try check(token)
        guard try await directory.currentAccount() == account else { throw SyncBootstrapError.accountChanged }
        try check(token)
    }
    private func check(_ token: UInt64) throws {
        try Task.checkCancellation()
        guard token == generation else { throw SyncBootstrapError.superseded }
    }
}
