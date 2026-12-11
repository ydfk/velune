import CryptoKit
import Foundation
import Testing
@testable import VeluneConfiguration

@Suite(.serialized) struct BackupCapacityTests {
    private func document(_ index: Int, yaml: Data = Data("rules: []".utf8), extraName: String = "") -> LibrarySyncDocument {
        let id = UUID()
        return LibrarySyncDocument(schemaVersion: 1, profileID: id, name: "Capacity \(index)" + extraName, source: .local,
            sourceRevisionID: UUID(), yaml: yaml, subscriptionURL: nil, order: index, collection: NodeCollectionSnapshot(profileID: id))
    }
    @Test func profileOverflowReportsCapacityAndEmptyArchiveRemainsInvalid() throws {
        let profiles = (0...BackupLimits.maximumProfiles).map { document($0) }
        #expect(throws: BackupError.limitExceeded) { try BackupArchive(profiles: profiles).encoded() }
        #expect(throws: BackupError.invalidArchive) { try BackupArchive(profiles: []).encoded() }
    }
    @Test func selectedOverflowExplainsCapacityWithoutMutatingLibrary() async throws {
        let f = try InboundFixture(); defer { f.remove() }
        let ids = Set((0...BackupLimits.maximumProfiles).map { _ in UUID() })
        await #expect(throws: BackupError.limitExceeded) { try await f.b.backupArchive(selecting: ids) }
        #expect(try await f.b.records().isEmpty)
        #expect(try await f.b.selectedProfileID() == nil)
        #expect(try await f.b.pendingSyncChanges().isEmpty)
    }
    @Test func maximumProfileBatchRestoresIntoEmptyStoreAndSurvivesReopen() async throws {
        let f = try InboundFixture(); defer { f.remove() }
        let archive = BackupArchive(profiles: (0..<BackupLimits.maximumProfiles).map { document($0) })
        let request = try BackupRestoreRequest(archive: archive, selectedIDs: Set(archive.profiles.map(\.profileID)))
        let result = try await f.b.restoreBackup(request)
        #expect(result.profileIDs.count == 128 && !result.joinedSync)
        #expect(Set(result.profileIDs).isDisjoint(with: archive.profiles.map(\.profileID)))
        let reopened = try ProfileLibrary(root: f.root.appendingPathComponent("b"), secrets: f.bSecrets, fetcher: InboundFetcher(), validator: InboundValidator())
        #expect(try await reopened.records().map(\.id) == result.profileIDs)
        #expect(try await reopened.records().map(\.name) == archive.profiles.map(\.name))
        #expect(try await reopened.selectedProfileID() == nil)
        #expect(try await reopened.activeSyncBinding() == nil)
        #expect(try await reopened.pendingSyncChanges().count == 128)
        #expect(try await reopened.backupArchive(selecting: Set(result.profileIDs)).profiles.count == 128)
    }
    @Test func encoderPreservesCanonicalV1BytesIncludingEscapesAndUnicode() throws {
        var profiles = [document(0, yaml: Data("# ?/?/ café 中文\nrules: []".utf8), extraName: " \"/\\")]
        let id = UUID()
        profiles.append(LibrarySyncDocument(schemaVersion: 1, profileID: id, name: "订阅", source: .subscription, sourceRevisionID: UUID(),
            yaml: Data("rules: []".utf8), subscriptionURL: URL(string: "https://fixture.invalid/path?token=synthetic"), order: 1, collection: NodeCollectionSnapshot(profileID: id)))
        let archive = BackupArchive(profiles: profiles)
        let reference = JSONEncoder(); reference.outputFormatting = .sortedKeys
        #expect(try archive.encoded() == reference.encode(archive))
        #expect(try BackupArchive.decode(archive.encoded()) == archive)
    }
    @Test func serializedLimitIncludesBase64AndMetadataAndAcceptsExact64MiB() throws {
        let maximum = BackupLimits.maximumPlaintextBytes
        // 16 份原文接近 48 MiB，Base64 与 JSON 元数据共同计入 64 MiB。
        let raw = Data(repeating: 97, count: 3 * 1024 * 1024 - 1023)
        let initial = (0..<16).map { document($0, yaml: raw) }
        let createdAt = Date(timeIntervalSinceReferenceDate: 0)
        let initialBytes = try BackupArchive(profiles: initial, createdAt: createdAt).encoded().count
        let remaining = maximum - initialBytes
        #expect(remaining > 0)
        var adjusted = initial
        let first = initial[0]
        adjusted[0] = LibrarySyncDocument(schemaVersion: 1, profileID: first.profileID,
            name: first.name + String(repeating: "x", count: remaining % 4), source: .local, sourceRevisionID: first.sourceRevisionID,
            yaml: Data(repeating: 97, count: raw.count + remaining / 4 * 3), subscriptionURL: nil, order: 0, collection: first.collection)
        let boundary = BackupArchive(profiles: adjusted, createdAt: createdAt)
        let plaintext = try boundary.encoded()
        #expect(plaintext.count == maximum)
        let sealed = try BackupCipher.seal(plaintext, password: "velune test fixture")
        #expect(sealed.count == BackupCipher.maximumFileBytes)
        let opened = try BackupCipher.open(sealed, password: "velune test fixture")
        #expect(opened == plaintext)
        #expect(try BackupArchive.decode(opened).profiles.count == 16)
        adjusted[2] = document(2, yaml: raw, extraName: "x")
        #expect(throws: BackupError.limitExceeded) { try BackupArchive(profiles: adjusted, createdAt: createdAt).encoded() }
        let oversized = (0..<16).map { document($0, yaml: Data(repeating: 97, count: 3 * 1024 * 1024)) }
        #expect(throws: BackupError.limitExceeded) { try BackupArchive(profiles: oversized).encoded() }
    }
}
