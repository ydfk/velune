import Foundation
import Testing
@testable import VeluneConfiguration

struct SnapshotResourceTests {
    private let firstName = String(repeating: "a", count: 64) + ".dat"
    private let secondName = String(repeating: "b", count: 64) + ".dat"

    private func withDirectory(_ run: (URL, SnapshotStore) async throws -> Void) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        try await run(directory, SnapshotStore(container: directory))
    }

    @Test func resourcesCommitTogetherAndRollbackTogether() async throws {
        try await withDirectory { directory, store in
            let first = RuntimeSnapshot(profileID: UUID(), yaml: Data("first".utf8), resources: [
                SnapshotResource(filename: firstName, content: Data("first resource".utf8))
            ])
            let second = RuntimeSnapshot(profileID: first.profileID, yaml: Data("second".utf8), resources: [
                SnapshotResource(filename: secondName, content: Data("second resource".utf8))
            ])
            for snapshot in [first, second] {
                try await store.saveCandidate(snapshot)
                try await store.activate(snapshot.revisionID)
                #expect(try SnapshotReader.active(in: directory) == snapshot)
            }
            #expect(try await store.rollback() == first)
        }
    }

    @Test func failedResourceIntegrityCheckPreservesActiveSnapshot() async throws {
        try await withDirectory { directory, store in
            let first = RuntimeSnapshot(profileID: UUID(), yaml: Data("first".utf8))
            try await store.saveCandidate(first)
            try await store.activate(first.revisionID)
            let candidate = RuntimeSnapshot(profileID: first.profileID, yaml: Data("second".utf8), resources: [
                SnapshotResource(filename: firstName, content: Data("original".utf8))
            ])
            try await store.saveCandidate(candidate)
            let file = SnapshotReader.snapshotDirectory(candidate.revisionID, in: directory)
                .appendingPathComponent("resources/" + firstName)
            try Data("tampered".utf8).write(to: file)
            await #expect(throws: SnapshotError.contentMismatch) { try await store.activate(candidate.revisionID) }
            #expect(try await store.active() == first)
        }
    }

    @Test func rejectsPathsDuplicatesAndResourceBudgets() async throws {
        try await withDirectory { _, store in
            for filename in ["../secret", "/tmp/secret", String(repeating: "A", count: 64) + ".dat", ".dat"] {
                let snapshot = RuntimeSnapshot(profileID: UUID(), yaml: Data("valid".utf8), resources: [
                    SnapshotResource(filename: filename, content: Data([1]))
                ])
                await #expect(throws: SnapshotError.invalidManifest) { try await store.saveCandidate(snapshot) }
            }
            let resource = SnapshotResource(filename: firstName, content: Data([1]))
            for resources in [[resource, resource], [SnapshotResource(filename: firstName, content: Data())],
                              [SnapshotResource(filename: firstName, content: Data(repeating: 0, count: SnapshotResources.maximumFileSize + 1))]] {
                await #expect(throws: SnapshotError.invalidManifest) {
                    try await store.saveCandidate(RuntimeSnapshot(profileID: UUID(), yaml: Data("valid".utf8), resources: resources))
                }
            }
            let tooMany = (0...SnapshotResources.maximumCount).map {
                SnapshotResourceManifest(filename: String(format: "%064x.dat", $0), byteCount: 1, digest: "synthetic")
            }
            #expect(throws: SnapshotError.invalidManifest) { try SnapshotResources.validate(tooMany) }
            let tooLarge = (0..<5).map {
                SnapshotResourceManifest(filename: String(format: "%064x.dat", $0), byteCount: SnapshotResources.maximumFileSize, digest: "synthetic")
            }
            #expect(throws: SnapshotError.invalidManifest) { try SnapshotResources.validate(tooLarge) }
        }
    }

    @Test func resourcesParticipateInRevisionIdentity() async throws {
        try await withDirectory { _, store in
            let original = RuntimeSnapshot(profileID: UUID(), yaml: Data("valid".utf8), resources: [
                SnapshotResource(filename: firstName, content: Data([1]))
            ])
            try await store.saveCandidate(original)
            try await store.saveCandidate(original)
            let modified = RuntimeSnapshot(profileID: original.profileID, revisionID: original.revisionID, yaml: original.yaml, resources: [
                SnapshotResource(filename: firstName, content: Data([2]))
            ])
            await #expect(throws: SnapshotError.revisionCollision) { try await store.saveCandidate(modified) }
        }
    }

    @Test func legacySnapshotRemainsReadable() async throws {
        try await withDirectory { directory, store in
            let snapshot = RuntimeSnapshot(profileID: UUID(), yaml: Data("legacy".utf8))
            try await store.saveCandidate(snapshot)
            let file = SnapshotReader.snapshotDirectory(snapshot.revisionID, in: directory).appendingPathComponent("manifest.json")
            var manifest = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
            manifest["schemaVersion"] = 1
            manifest.removeValue(forKey: "resources")
            try JSONSerialization.data(withJSONObject: manifest).write(to: file)
            #expect(try SnapshotReader.revision(snapshot.revisionID, in: directory) == snapshot)
        }
    }

    @Test func rejectsSymbolicLinkResourcesAndManifestPathInjection() async throws {
        try await withDirectory { directory, store in
            let snapshot = RuntimeSnapshot(profileID: UUID(), yaml: Data("valid".utf8), resources: [
                SnapshotResource(filename: firstName, content: Data([1]))
            ])
            try await store.saveCandidate(snapshot)
            let snapshotDirectory = SnapshotReader.snapshotDirectory(snapshot.revisionID, in: directory)
            let file = snapshotDirectory.appendingPathComponent("resources/" + firstName)
            let outside = directory.appendingPathComponent("synthetic-outside.dat")
            try Data([1]).write(to: outside)
            try FileManager.default.removeItem(at: file)
            try FileManager.default.createSymbolicLink(at: file, withDestinationURL: outside)
            #expect(throws: SnapshotError.invalidManifest) { try SnapshotReader.revision(snapshot.revisionID, in: directory) }
            let manifestFile = snapshotDirectory.appendingPathComponent("manifest.json")
            var manifest = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: manifestFile)) as? [String: Any])
            var entries = try #require(manifest["resources"] as? [[String: Any]])
            entries[0]["filename"] = "../synthetic-outside.dat"
            manifest["resources"] = entries
            try JSONSerialization.data(withJSONObject: manifest).write(to: manifestFile)
            #expect(throws: SnapshotError.invalidManifest) { try SnapshotReader.revision(snapshot.revisionID, in: directory) }
        }
    }
}

extension SnapshotResourceTests {
    @Test func extensionReadStreamsResourcesAndRejectsChangedTail() async throws {
        try await withDirectory { directory, store in
            let content = Data(repeating: 7, count: 3 * 65536 + 17)
            let snapshot = RuntimeSnapshot(profileID: UUID(), yaml: Data("frozen".utf8), resources: [
                SnapshotResource(filename: firstName, content: content)
            ])
            try await store.saveCandidate(snapshot)
            try await store.activate(snapshot.revisionID)
            let configuration = try SnapshotReader.activeConfiguration(in: directory)
            #expect(configuration.profileID == snapshot.profileID)
            #expect(configuration.revisionID == snapshot.revisionID)
            #expect(configuration.yaml == snapshot.yaml)
            let file = SnapshotReader.snapshotDirectory(snapshot.revisionID, in: directory)
                .appendingPathComponent("resources/" + firstName)
            let handle = try FileHandle(forWritingTo: file)
            try handle.seek(toOffset: UInt64(content.count - 1))
            try handle.write(contentsOf: Data([8]))
            try handle.close()
            #expect(throws: SnapshotError.contentMismatch) { try SnapshotReader.activeConfiguration(in: directory) }
        }
    }
}
