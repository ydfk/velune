import CryptoKit
import Foundation
import Testing
@testable import VeluneSync

struct SyncCausalClockTests {
    @Test func orderingMergingAndReplicaIsolationDoNotUseWallTime() throws {
        let a = UUID(), b = UUID(), empty = SyncCausalClock()
        let first = try empty.incrementing(replicaID: a), next = try first.incrementing(replicaID: a)
        let sibling = try empty.incrementing(replicaID: b)
        #expect(first.relation(to: next) == .precedes)
        #expect(next.relation(to: first) == .succeeds)
        #expect(first.relation(to: sibling) == .concurrent)
        let merged = try first.merging(sibling)
        #expect(merged.relation(to: first) == .succeeds)
        #expect(merged.relation(to: sibling) == .succeeds)
        #expect(try SyncCausalClock.decode(merged.encoded()) == merged)
        #expect(merged.relation(to: merged) == .equal)
    }
    @Test func authenticatedClockCannotBeChangedAndLegacyStillDecrypts() throws {
        let key = SymmetricKey(size: .bits256), keyID = UUID(), space = UUID()
        let clock = try SyncCausalClock().incrementing(replicaID: UUID())
        let version = SyncRecordVersion(profileID: UUID(), revisionID: UUID())
        let encrypted = try SyncRecordCipher.seal(document: Data("document".utf8), version: version, spaceID: space, keyID: keyID, key: key, clock: clock)
        #expect(encrypted.schemaVersion == 2)
        #expect(try SyncRecordCipher.open(encrypted, spaceID: space, keyID: keyID, key: key) == Data("document".utf8))
        let altered = EncryptedSyncRecord(schemaVersion: 2, spaceID: space, keyID: keyID, version: version,
            parentRevisionID: nil, deleted: false, sealedBytes: encrypted.sealedBytes, clock: try clock.incrementing(replicaID: UUID()))
        #expect(throws: (any Error).self) { try SyncRecordCipher.open(altered, spaceID: space, keyID: keyID, key: key) }
        let legacy = try SyncRecordCipher.seal(document: nil, version: version, spaceID: space, keyID: keyID, key: key)
        #expect(legacy.schemaVersion == 1 && legacy.clock == nil)
        #expect(try SyncRecordCipher.open(legacy, spaceID: space, keyID: keyID, key: key) == nil)
    }
    @Test func malformedCountersAndOverflowAreRejected() throws {
        #expect(throws: SyncClockError.invalidClock) { try SyncCausalClock(components: ["invalid": 1]) }
        #expect(throws: SyncClockError.invalidClock) { try SyncCausalClock(components: [UUID().uuidString.lowercased(): 0]) }
        let id = UUID(), full = try SyncCausalClock(components: [id.uuidString.lowercased(): UInt64.max])
        #expect(throws: SyncClockError.limitReached) { try full.incrementing(replicaID: id) }
        let entries = Dictionary(uniqueKeysWithValues: (0..<SyncCausalClock.maximumReplicas).map { _ in (UUID().uuidString.lowercased(), UInt64(1)) })
        let bounded = try SyncCausalClock(components: entries)
        #expect(throws: SyncClockError.limitReached) { try bounded.incrementing(replicaID: UUID()) }
    }
}
