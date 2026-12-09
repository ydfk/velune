import CloudKit
import CryptoKit
import Foundation
import Testing
@testable import VeluneSync

private enum BootstrapFixtureError: Error, Equatable { case responseLost }
private actor BootstrapVault: SyncKeyVault {
    private var keys: [String: SymmetricKey] = [:]
    private var rejecting = false
    private(set) var writes = 0
    func rejectWrites() { rejecting = true }
    func key(for reference: SyncKeyReference) -> SymmetricKey? { keys[reference.accountName] }
    func addKey(_ key: SymmetricKey, for reference: SyncKeyReference) throws {
        if rejecting { throw SyncKeychainError.locked }
        if let old = keys[reference.accountName] {
            guard old.withUnsafeBytes({ Data($0) }) == key.withUnsafeBytes({ Data($0) }) else { throw SyncBootstrapError.keyMismatch }
            return
        }
        keys[reference.accountName] = key; writes += 1
    }
}

private actor BootstrapDirectory: SyncSpaceDirectory {
    private var account: SyncAccountIdentity
    private var selected: SyncSpaceDescriptor?
    private let simultaneous: Bool
    private var proposals: [(SyncSpaceDescriptor, CheckedContinuation<SyncSpaceDescriptor, any Error>)] = []
    private var loseNextResponse = false
    private var blockRead = false
    private var readContinuation: CheckedContinuation<SyncSpaceDescriptor?, any Error>?
    private var entered: CheckedContinuation<Void, Never>?
    private(set) var creates = 0
    init(account: SyncAccountIdentity, descriptor: SyncSpaceDescriptor? = nil, simultaneous: Bool = false) {
        self.account = account; selected = descriptor; self.simultaneous = simultaneous
    }
    func currentAccount() -> SyncAccountIdentity { account }
    func descriptor(for account: SyncAccountIdentity) async throws -> SyncSpaceDescriptor? {
        guard account == self.account else { throw SyncBootstrapError.accountChanged }
        if blockRead {
            blockRead = false
            return try await withCheckedThrowingContinuation { readContinuation = $0; entered?.resume(); entered = nil }
        }
        return selected
    }
    func createIfAbsent(_ candidate: SyncSpaceDescriptor, account: SyncAccountIdentity) async throws -> SyncSpaceDescriptor {
        guard account == self.account else { throw SyncBootstrapError.accountChanged }
        creates += 1
        if let selected { return selected }
        if simultaneous {
            return try await withCheckedThrowingContinuation { continuation in
                proposals.append((candidate, continuation))
                if proposals.count == 2 {
                    selected = proposals[0].0
                    for (_, continuation) in proposals { continuation.resume(returning: selected!) }
                    proposals.removeAll()
                }
            }
        }
        selected = candidate
        if loseNextResponse { loseNextResponse = false; throw BootstrapFixtureError.responseLost }
        return candidate
    }
    func loseResponse() { loseNextResponse = true }
    func changeAccount(_ account: SyncAccountIdentity) { self.account = account; selected = nil }
    func blockNextRead() { blockRead = true }
    func waitForRead() async { if readContinuation != nil { return }; await withCheckedContinuation { entered = $0 } }
    func resumeRead(_ descriptor: SyncSpaceDescriptor?) { readContinuation?.resume(returning: descriptor); readContinuation = nil }
}

@Suite(.timeLimit(.minutes(1)))
struct SyncBootstrapTests {
    private func account(_ name: String = "synthetic-owner", container: String = "iCloud.dev.velune.prototype") throws -> SyncAccountIdentity {
        try SyncAccountIdentity(containerIdentifier: container, accountRecordName: name)
    }
    private func opened(_ result: SyncBootstrapResult) throws -> OpenedSyncSpace {
        guard case .ready(let opened) = result else { throw SyncBootstrapError.invalidDescriptor }
        return opened
    }

    @Test func descriptorProofBindsAccountContainerSpaceAndKeyIdentity() throws {
        let account = try account(), key = SymmetricKey(size: .bits256)
        let descriptor = try SyncSpaceDescriptor.create(account: account, key: key)
        try descriptor.verify(key: key, account: account)
        #expect(throws: SyncBootstrapError.keyMismatch) { try descriptor.verify(key: SymmetricKey(size: .bits256), account: account) }
        #expect(throws: SyncBootstrapError.accountChanged) { try descriptor.validate(for: self.account("another-owner")) }
        #expect(throws: SyncBootstrapError.accountChanged) { try descriptor.validate(for: self.account(container: "iCloud.dev.other")) }
        let altered = SyncSpaceDescriptor(schemaVersion: 1, containerIdentifier: account.containerIdentifier,
            accountDigest: account.accountDigest, spaceID: UUID(), keyID: descriptor.keyID, keyProof: descriptor.keyProof)
        #expect(throws: SyncBootstrapError.keyMismatch) { try altered.verify(key: key, account: account) }
        let unknown = SyncSpaceDescriptor(schemaVersion: 2, containerIdentifier: account.containerIdentifier,
            accountDigest: account.accountDigest, spaceID: descriptor.spaceID, keyID: descriptor.keyID, keyProof: descriptor.keyProof)
        #expect(throws: SyncBootstrapError.unsupportedSchema) { try unknown.validate(for: account) }
        #expect(throws: SyncBootstrapError.invalidAccount) { try self.account(container: "iCloud.bad/path") }
        #expect(throws: SyncBootstrapError.invalidAccount) { try self.account(container: "iCloud.") }
    }

    @Test func cloudDescriptorRecordIsFreshStrictAndContainsNoRawKey() throws {
        let account = try account(), key = SymmetricKey(size: .bits256)
        let descriptor = try SyncSpaceDescriptor.create(account: account, key: key)
        let record = try CloudSpaceDescriptorCodec.record(descriptor, account: account)
        #expect(record.recordChangeTag == nil)
        #expect(Set(record.allKeys()) == ["schema", "container", "account", "space", "key", "proof"])
        #expect(try CloudSpaceDescriptorCodec.descriptor(record, account: account) == descriptor)
        record["schema"] = 99 as CKRecordValue
        #expect(throws: SyncBootstrapError.unsupportedSchema) { try CloudSpaceDescriptorCodec.descriptor(record, account: account) }
        record["schema"] = 1 as CKRecordValue
        record["rawKey"] = Data(repeating: 1, count: 32) as CKRecordValue
        #expect(throws: SyncBootstrapError.invalidDescriptor) { try CloudSpaceDescriptorCodec.descriptor(record, account: account) }
    }

    @Test func existingSpaceWaitsForLateKeyWithoutGeneratingOrReplacingAnything() async throws {
        let account = try account(), key = SymmetricKey(size: .bits256)
        let descriptor = try SyncSpaceDescriptor.create(account: account, key: key)
        let directory = BootstrapDirectory(account: account, descriptor: descriptor), vault = BootstrapVault()
        let coordinator = SyncBootstrapCoordinator(directory: directory, vault: vault)
        for result in [try await coordinator.inspect(), try await coordinator.create()] {
            guard case .waitingForKey(let owner, let waiting) = result else { Issue.record("缺少既有密钥时必须等待"); return }
            #expect(owner == account && waiting == descriptor)
        }
        #expect(await vault.writes == 0)
        #expect(await directory.creates == 0)
        try await vault.addKey(key, for: descriptor.reference(account: account))
        let opened = try opened(await coordinator.inspect())
        #expect(opened.descriptor == descriptor)
        try descriptor.verify(key: opened.key, account: account)
    }

    @Test func simultaneousDevicesElectOneSpaceAndLoserWaitsForWinningKey() async throws {
        let account = try account(), directory = BootstrapDirectory(account: account, simultaneous: true)
        let firstVault = BootstrapVault(), secondVault = BootstrapVault()
        let first = SyncBootstrapCoordinator(directory: directory, vault: firstVault)
        let second = SyncBootstrapCoordinator(directory: directory, vault: secondVault)
        async let firstResult = first.create()
        async let secondResult = second.create()
        let results = try await [firstResult, secondResult]
        let ready = results.compactMap { result -> OpenedSyncSpace? in if case .ready(let value) = result { return value }; return nil }
        #expect(ready.count == 1)
        let winner = try #require(ready.first)
        let waiting = results.compactMap { result -> SyncSpaceDescriptor? in if case .waitingForKey(_, let descriptor) = result { return descriptor }; return nil }
        #expect(waiting == [winner.descriptor])
        #expect(await directory.creates == 2)
        let reference = try winner.descriptor.reference(account: account)
        try await firstVault.addKey(winner.key, for: reference)
        try await secondVault.addKey(winner.key, for: reference)
        #expect(try opened(await first.inspect()).descriptor == winner.descriptor)
        #expect(try opened(await second.inspect()).descriptor == winner.descriptor)
    }

    @Test func keychainFailurePreventsPublishingSpaceAndDoesNotDowngrade() async throws {
        let directory = BootstrapDirectory(account: try account()), vault = BootstrapVault()
        await vault.rejectWrites()
        let coordinator = SyncBootstrapCoordinator(directory: directory, vault: vault)
        await #expect(throws: SyncKeychainError.self) { try await coordinator.create() }
        #expect(await directory.creates == 0)
        #expect(await vault.writes == 0)
    }

    @Test func wrongKeyAndUnknownSchemaPreserveExistingSpace() async throws {
        let account = try account(), key = SymmetricKey(size: .bits256)
        let descriptor = try SyncSpaceDescriptor.create(account: account, key: key)
        let vault = BootstrapVault(), directory = BootstrapDirectory(account: account, descriptor: descriptor)
        try await vault.addKey(SymmetricKey(size: .bits256), for: descriptor.reference(account: account))
        let coordinator = SyncBootstrapCoordinator(directory: directory, vault: vault)
        await #expect(throws: SyncBootstrapError.keyMismatch) { try await coordinator.create() }
        #expect(await vault.writes == 1)
        #expect(await directory.creates == 0)
        let unknown = SyncSpaceDescriptor(schemaVersion: 99, containerIdentifier: account.containerIdentifier,
            accountDigest: account.accountDigest, spaceID: descriptor.spaceID, keyID: descriptor.keyID, keyProof: descriptor.keyProof)
        let unknownCoordinator = SyncBootstrapCoordinator(directory: BootstrapDirectory(account: account, descriptor: unknown), vault: vault)
        await #expect(throws: SyncBootstrapError.unsupportedSchema) { try await unknownCoordinator.inspect() }
        #expect(await vault.writes == 1)
    }

    @Test func ambiguousCloudCommitRecoversPreviouslySavedKeyOnNextInspection() async throws {
        let account = try account(), directory = BootstrapDirectory(account: account), vault = BootstrapVault()
        await directory.loseResponse()
        let coordinator = SyncBootstrapCoordinator(directory: directory, vault: vault)
        await #expect(throws: BootstrapFixtureError.responseLost) { try await coordinator.create() }
        #expect(await vault.writes == 1)
        let opened = try opened(await coordinator.inspect())
        try opened.descriptor.verify(key: opened.key, account: account)
        #expect(await vault.writes == 1)
        #expect(await directory.creates == 1)
    }

    @Test func supersededAccountReadCannotReturnOldReadySpace() async throws {
        let first = try account(), second = try account("synthetic-other-owner")
        let directory = BootstrapDirectory(account: first), vault = BootstrapVault()
        let coordinator = SyncBootstrapCoordinator(directory: directory, vault: vault)
        await directory.blockNextRead()
        let old = Task { try await coordinator.inspect() }
        await directory.waitForRead()
        await directory.changeAccount(second)
        let result = try await coordinator.inspect()
        guard case .unconfigured(let current) = result else { Issue.record("新账号应独立检查"); return }
        #expect(current == second)
        await directory.resumeRead(nil)
        await #expect(throws: SyncBootstrapError.superseded) { try await old.value }
        #expect(await vault.writes == 0)
    }
}
