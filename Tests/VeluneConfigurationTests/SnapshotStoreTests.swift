import Foundation
import Testing
@testable import VeluneConfiguration

struct SnapshotStoreTests {
    private func withDirectory(_ run: (URL) async throws -> Void) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        try await run(directory)
    }

    @Test func candidateDoesNotBecomeActiveUntilCommitted() async throws {
        try await withDirectory { directory in
            let store = SnapshotStore(container: directory)
            let snapshot = RuntimeSnapshot(profileID: UUID(), yaml: Data("rules: []".utf8))
            try await store.saveCandidate(snapshot)
            await #expect(throws: SnapshotError.missingActiveSnapshot) { try await store.active() }
            try await store.activate(snapshot.revisionID)
            #expect(try await store.active() == snapshot)
            #expect(try SnapshotReader.active(in: directory) == snapshot)
        }
    }

    @Test func failedActivationPreservesLastVersionAndRollbackWorks() async throws {
        try await withDirectory { directory in
            let store = SnapshotStore(container: directory)
            let first = RuntimeSnapshot(profileID: UUID(), yaml: Data("first".utf8))
            let second = RuntimeSnapshot(profileID: first.profileID, yaml: Data("second".utf8))
            try await store.saveCandidate(first)
            try await store.activate(first.revisionID)
            await #expect(throws: (any Error).self) { try await store.activate(UUID()) }
            #expect(try await store.active() == first)
            try await store.saveCandidate(second)
            try await store.activate(second.revisionID)
            try await store.activate(second.revisionID)
            #expect(try await store.active() == second)
            #expect(try await store.rollback() == first)
            #expect(try await store.active() == first)
        }
    }

    @Test func revisionCannotBeReusedWithDifferentContent() async throws {
        try await withDirectory { directory in
            let store = SnapshotStore(container: directory)
            let first = RuntimeSnapshot(profileID: UUID(), yaml: Data("first".utf8))
            try await store.saveCandidate(first)
            try await store.saveCandidate(first)
            let changed = RuntimeSnapshot(profileID: first.profileID, revisionID: first.revisionID, yaml: Data("changed".utf8))
            await #expect(throws: SnapshotError.revisionCollision) { try await store.saveCandidate(changed) }
        }
    }

    @Test func tamperingIsRejectedBeforeActivation() async throws {
        try await withDirectory { directory in
            let store = SnapshotStore(container: directory)
            let snapshot = RuntimeSnapshot(profileID: UUID(), yaml: Data("valid".utf8))
            try await store.saveCandidate(snapshot)
            let yaml = directory.appendingPathComponent("runtime-snapshots/\(snapshot.revisionID.uuidString)/config.yaml")
            try Data("broken".utf8).write(to: yaml)
            await #expect(throws: SnapshotError.contentMismatch) { try await store.activate(snapshot.revisionID) }
        }
    }

    @Test func malformedPointerAndOversizeAreRejected() async throws {
        try await withDirectory { directory in
            let store = SnapshotStore(container: directory)
            let content = Data(repeating: 0, count: SnapshotReader.maximumSize + 1)
            await #expect(throws: SnapshotError.oversizedContent) {
                try await store.saveCandidate(RuntimeSnapshot(profileID: UUID(), yaml: content))
            }
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try Data("{\"schemaVersion\":1,\"revisionID\":\"../../secret\"}".utf8)
                .write(to: directory.appendingPathComponent("active-snapshot.json"))
            #expect(throws: SnapshotError.invalidManifest) { try SnapshotReader.active(in: directory) }
        }
    }
}

extension SnapshotStoreTests {
    @Test func corruptedCurrentCanBeReplacedWithoutLosingBackup() async throws {
        try await withDirectory { directory in
            let store = SnapshotStore(container: directory)
            let first = RuntimeSnapshot(profileID: UUID(), yaml: Data("first".utf8))
            let second = RuntimeSnapshot(profileID: first.profileID, yaml: Data("second".utf8))
            let third = RuntimeSnapshot(profileID: first.profileID, yaml: Data("third".utf8))
            for snapshot in [first, second] {
                try await store.saveCandidate(snapshot)
                try await store.activate(snapshot.revisionID)
            }
            let corrupted = directory.appendingPathComponent("runtime-snapshots/\(second.revisionID.uuidString)/config.yaml")
            try Data("tampered".utf8).write(to: corrupted)
            try await store.saveCandidate(third)
            try await store.activate(third.revisionID)
            #expect(try await store.active() == third)
            #expect(try await store.rollback() == first)
        }
    }
}

extension SnapshotStoreTests {
    @Test func conditionalRollbackCannotReplaceANewerActivation() async throws {
        try await withDirectory { directory in
            let store = SnapshotStore(container: directory)
            let first = RuntimeSnapshot(profileID: UUID(), yaml: Data("first".utf8))
            let second = RuntimeSnapshot(profileID: first.profileID, yaml: Data("second".utf8))
            for snapshot in [first, second] {
                try await store.saveCandidate(snapshot)
                try await store.activate(snapshot.revisionID)
            }
            #expect(try await store.rollback(ifActiveRevisionID: first.revisionID) == nil)
            #expect(try await store.active() == second)
            #expect(try await store.rollback(ifActiveRevisionID: second.revisionID) == first)
            #expect(try await store.rollback(ifActiveRevisionID: second.revisionID) == nil)
            #expect(try await store.active() == first)
        }
    }
}

extension SnapshotStoreTests {
    @Test func sourceRevisionIsRequiredByNewFormatAndParticipatesInSnapshotIdentity() async throws {
        try await withDirectory { directory in
            let store = SnapshotStore(container: directory), sourceRevision = UUID()
            let snapshot = RuntimeSnapshot(profileID: UUID(), yaml: Data("synthetic".utf8), sourceRevisionID: sourceRevision)
            try await store.saveCandidate(snapshot)
            try await store.activate(snapshot.revisionID)
            #expect(try SnapshotReader.activeConfiguration(in: directory).sourceRevisionID == sourceRevision)
            let other = RuntimeSnapshot(profileID: snapshot.profileID, revisionID: snapshot.revisionID,
                                        yaml: snapshot.yaml, sourceRevisionID: UUID())
            await #expect(throws: SnapshotError.revisionCollision) { try await store.saveCandidate(other) }
            let manifest = directory.appendingPathComponent("runtime-snapshots").appendingPathComponent(snapshot.revisionID.uuidString).appendingPathComponent("manifest.json")
            var fields = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: manifest)) as? [String: Any])
            #expect(fields["schemaVersion"] as? Int == 3)
            fields.removeValue(forKey: "sourceRevisionID")
            try JSONSerialization.data(withJSONObject: fields).write(to: manifest)
            #expect(throws: SnapshotError.invalidManifest) { try SnapshotReader.activeConfiguration(in: directory) }
        }
    }
}
