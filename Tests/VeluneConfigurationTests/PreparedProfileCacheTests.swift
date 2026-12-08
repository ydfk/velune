import Foundation
import Testing
@testable import VeluneConfiguration

struct PreparedProfileCacheTests {
    private let source = Data("synthetic original".utf8)
    private let yaml = Data("rules: [MATCH,DIRECT]".utf8)
    private var catalog: OfflineNodeCatalog {
        OfflineNodeCatalog(mode: "rule", groups: [
            CatalogGroup(name: "Choice", type: "Selector", defaultSelection: "A", selectable: true,
                         members: [CatalogMember(name: "A", type: "Direct")])
        ])
    }

    @Test func reopenBindsPreparedResourcesToExactSourceRevisionAndContent() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let id = UUID(), revision = UUID()
        let cache = PreparedProfileCache(root: root)
        let resource = SnapshotResource(filename: String(repeating: "a", count: 64) + ".dat", content: Data("payload".utf8))
        let saved = try await cache.save(profileID: id, sourceRevisionID: revision, source: source, yaml: yaml,
                                        resources: [resource], catalog: catalog, catalogAvailability: .available)
        let reopened = PreparedProfileCache(root: root)
        let restored = try #require(try await reopened.load(profileID: id, sourceRevisionID: revision, source: source))
        #expect(restored.snapshot == saved.snapshot)
        #expect(restored.catalog == catalog)
        #expect(try await reopened.load(profileID: id, sourceRevisionID: UUID(), source: source) == nil)
        #expect(try await reopened.load(profileID: id, sourceRevisionID: revision, source: Data("changed".utf8)) == nil)
        #expect(try await reopened.load(profileID: UUID(), sourceRevisionID: revision, source: source) == nil)
    }

    @Test func corruptResourceAndCatalogCannotBeUsedAndFailedReplacementKeepsLastGood() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let id = UUID(), revision = UUID(), cache = PreparedProfileCache(root: root)
        let resource = SnapshotResource(filename: String(repeating: "b", count: 64) + ".dat", content: Data("resource".utf8))
        let original = try await cache.save(profileID: id, sourceRevisionID: revision, source: source, yaml: yaml,
                                           resources: [resource], catalog: catalog, catalogAvailability: .available)
        await #expect(throws: (any Error).self) {
            try await cache.save(profileID: id, sourceRevisionID: revision, source: source, yaml: Data(),
                                 resources: [], catalog: catalog, catalogAvailability: .available)
        }
        #expect(try await cache.load(profileID: id, sourceRevisionID: revision, source: source)?.snapshot == original.snapshot)
        let objects = try FileManager.default.contentsOfDirectory(at: root.appendingPathComponent("objects"), includingPropertiesForKeys: nil)
        let directory = try #require(objects.first)
        try Data("tampered".utf8).write(to: directory.appendingPathComponent("catalog.json"))
        await #expect(throws: (any Error).self) { try await cache.load(profileID: id, sourceRevisionID: revision, source: source) }
        let repaired = try await cache.save(profileID: id, sourceRevisionID: revision, source: source, yaml: yaml,
                                           resources: [resource], catalog: catalog, catalogAvailability: .available)
        let repairedDirectory = try #require(try FileManager.default.contentsOfDirectory(at: root.appendingPathComponent("objects"), includingPropertiesForKeys: nil).first)
        let resourceFile = repairedDirectory.appendingPathComponent("runtime-snapshots").appendingPathComponent(repaired.snapshot.revisionID.uuidString)
            .appendingPathComponent("resources").appendingPathComponent(resource.filename)
        try Data("bad".utf8).write(to: resourceFile)
        await #expect(throws: (any Error).self) { try await cache.load(profileID: id, sourceRevisionID: revision, source: source) }
    }

    @Test func evictionRemovesOnlyRebuildableCachesAndUnpublishedObjects() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let first = UUID(), second = UUID(), revision = UUID()
        let cache = PreparedProfileCache(root: root, maximumEntries: 1)
        _ = try await cache.save(profileID: first, sourceRevisionID: revision, source: source, yaml: yaml,
                                 resources: [], catalog: catalog, catalogAvailability: .available, preparedAt: Date(timeIntervalSince1970: 10))
        let orphan = root.appendingPathComponent("objects").appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: orphan, withIntermediateDirectories: true)
        let userFile = root.appendingPathComponent("personal-do-not-touch")
        try Data("keep".utf8).write(to: userFile)
        _ = try await cache.save(profileID: second, sourceRevisionID: revision, source: source, yaml: yaml,
                                 resources: [], catalog: catalog, catalogAvailability: .available, preparedAt: Date(timeIntervalSince1970: 20))
        #expect(try await cache.load(profileID: first, sourceRevisionID: revision, source: source) == nil)
        #expect(try await cache.load(profileID: second, sourceRevisionID: revision, source: source) != nil)
        #expect(!FileManager.default.fileExists(atPath: orphan.path))
        #expect(try Data(contentsOf: userFile) == Data("keep".utf8))
        try await cache.remove(profileID: second)
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("objects").path).isEmpty)
    }

    @Test func deletedProfileCacheIsPrunedAfterInterruptedRemoval() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let id = UUID(), revision = UUID(), cache = PreparedProfileCache(root: root)
        _ = try await cache.save(profileID: id, sourceRevisionID: revision, source: source, yaml: yaml,
                                 resources: [], catalog: catalog, catalogAvailability: .available)
        let reopened = PreparedProfileCache(root: root)
        try await reopened.prune(validProfileIDs: [])
        #expect(try await reopened.load(profileID: id, sourceRevisionID: revision, source: source) == nil)
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("objects").path).isEmpty)
    }

    @Test func concurrentPublicationsLeaveOneCompleteCacheAndNoOrphan() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let id = UUID(), revision = UUID(), cache = PreparedProfileCache(root: root), value = catalog
        let source = source, yaml = yaml
        await withTaskGroup(of: Void.self) { tasks in
            for _ in 0..<2 {
                tasks.addTask {
                    do {
                        _ = try await cache.save(profileID: id, sourceRevisionID: revision, source: source, yaml: yaml,
                                                 resources: [], catalog: value, catalogAvailability: .available)
                    } catch is CancellationError {}
                    catch { Issue.record(error) }
                }
            }
        }
        #expect(try await cache.load(profileID: id, sourceRevisionID: revision, source: source)?.catalog == catalog)
        try await cache.cleanup()
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("objects").path).count == 1)
    }

    @Test func catalogBudgetDoesNotPreventCachingUsableConfiguration() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let id = UUID(), revision = UUID(), cache = PreparedProfileCache(root: root)
        let saved = try await cache.save(profileID: id, sourceRevisionID: revision, source: source, yaml: yaml,
                                        resources: [], catalog: nil, catalogAvailability: .exceedsLimit)
        #expect(saved.catalog == nil)
        #expect(try await cache.load(profileID: id, sourceRevisionID: revision, source: source)?.catalogAvailability == .exceedsLimit)
        let small = PreparedProfileCache(root: root.appendingPathComponent("small"), maximumBytes: 1)
        await #expect(throws: PreparationCacheError.self) {
            try await small.save(profileID: id, sourceRevisionID: revision, source: source, yaml: yaml,
                                 resources: [], catalog: nil, catalogAvailability: .unavailable)
        }
    }
}
