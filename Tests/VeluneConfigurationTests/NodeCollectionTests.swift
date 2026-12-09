import Foundation
import SwiftData
import Testing
@testable import VeluneConfiguration

private struct CollectionDependencies: ProfileValidating, SubscriptionFetching, ProfileSecretStoring {
    func validate(_ content: Data) async throws {}
    func fetch(_ url: URL, etag: String?) async throws -> DownloadedSubscription { throw NodeCollectionError.unavailable }
    func saveSource(_ url: URL, for id: UUID) throws {}
    func source(for id: UUID) throws -> URL { throw NodeCollectionError.unavailable }
    func removeSource(for id: UUID) throws {}
}

struct NodeCollectionTests {
    private func library(_ root: URL) throws -> ProfileLibrary {
        let fixture = CollectionDependencies()
        return try ProfileLibrary(root: root, secrets: fixture, fetcher: fixture, validator: fixture)
    }

    @Test func collectionsPersistAcrossReopenRemainProfileLocalAndFollowYAMLRevision() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let first = try library(root)
        let profile = try await first.importLocal(name: "First", content: Data("rules: [MATCH,DIRECT]".utf8))
        let other = try await first.importLocal(name: "Second", content: Data("rules: [MATCH,DIRECT]".utf8))
        let bookmark = NodeFavorite(group: "Choice", node: "B", kind: "VLESS")
        let saved = try await first.updateNodeCollection(for: profile.id, edit: .favorite(bookmark, enabled: true))
        let pinned = try await first.updateNodeCollection(for: profile.id, edit: .pin(PinnedNodeGroup(name: "Choice", kind: "Selector"), enabled: true))
        #expect(pinned.parentRevisionID == saved.revisionID)
        let sorted = try await first.updateNodeCollection(for: profile.id, edit: .sort(group: "Choice", order: .latency))
        #expect(try await first.nodeCollection(for: other.id).favorites.isEmpty)
        _ = try await first.editLocal(profile.id, content: Data("mode: direct\nrules: [MATCH,DIRECT]".utf8))
        let reopened = try library(root)
        let restored = try await reopened.nodeCollection(for: profile.id)
        #expect(restored.favorites == [bookmark])
        #expect(restored.pins.first?.name == "Choice")
        #expect(restored.revisionID == sorted.revisionID)
        #expect(restored.sortOrders["Choice"] == .latency)
        #expect(try await reopened.selectedProfileID() == nil)
    }

    @Test func editsAreIdempotentReorderingIsExactAndRemovalClearsCollection() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try library(root)
        let profile = try await store.importLocal(name: "Profile", content: Data("rules: [MATCH,DIRECT]".utf8))
        let a = NodeFavorite(group: "Choice", node: "A", kind: "Direct")
        let b = NodeFavorite(group: "Choice", node: "B", kind: "Direct")
        let saved = try await store.updateNodeCollection(for: profile.id, edit: .favorite(a, enabled: true))
        let unchanged = try await store.updateNodeCollection(for: profile.id, edit: .favorite(a, enabled: true))
        #expect(unchanged.revisionID == saved.revisionID)
        _ = try await store.updateNodeCollection(for: profile.id, edit: .favorite(b, enabled: true))
        await #expect(throws: NodeCollectionError.self) {
            try await store.updateNodeCollection(for: profile.id, edit: .reorderFavorites([a.id, a.id]))
        }
        #expect(try await store.nodeCollection(for: profile.id).favorites == [a, b])
        let moved = try await store.updateNodeCollection(for: profile.id, edit: .reorderFavorites([b.id, a.id]))
        #expect(moved.favorites == [b, a])
        _ = try await store.updateNodeCollection(for: profile.id, edit: .favorite(b, enabled: false))
        #expect(try await store.nodeCollection(for: profile.id).favorites == [a])
        #expect(try await store.remove(profile.id))
        let schema = Schema([StoredProfile.self, LibraryDeviceState.self, PendingProfileRemoval.self, StoredNodeCollection.self, StoredLibraryChange.self, StoredLibrarySyncMembership.self, StoredLibrarySyncExport.self, StoredLibrarySyncReplica.self, PendingCredentialCleanup.self, StoredLibrarySyncConflict.self])
        let container = try ModelContainer(for: schema, configurations: [ModelConfiguration(schema: schema, url: root.appendingPathComponent("library.sqlite"), cloudKitDatabase: .none)])
        #expect(try ModelContext(container).fetchCount(FetchDescriptor<StoredNodeCollection>()) == 0)
        await #expect(throws: ProfileLibraryError.notFound) { try await store.nodeCollection(for: profile.id) }
    }

    @Test func schemaAdditionRetainsPreviouslySavedProfiles() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let id = UUID(), revision = UUID()
        do {
            let schema = Schema([StoredProfile.self, LibraryDeviceState.self, PendingProfileRemoval.self])
            let container = try ModelContainer(for: schema, configurations: [ModelConfiguration(schema: schema, url: root.appendingPathComponent("library.sqlite"), cloudKitDatabase: .none)])
            let context = ModelContext(container)
            context.autosaveEnabled = false
            let files = ProfileFiles(root: root), yaml = Data("rules: [MATCH,DIRECT]".utf8)
            let digest = try files.write(yaml, profile: id, revision: revision)
            let record = ProfileRecord(id: id, name: "Before collections", source: .local, revisionID: revision, updatedAt: Date(), order: 0, usage: nil)
            context.insert(try StoredProfile(record: record, digest: digest, etag: nil))
            try context.save()
        }
        let migrated = try library(root)
        #expect(try await migrated.records().first?.id == id)
        #expect(try await migrated.content(for: id) == Data("rules: [MATCH,DIRECT]".utf8))
        #expect(try await migrated.nodeCollection(for: id).favorites.isEmpty)
        _ = try await migrated.updateNodeCollection(for: id, edit: .pin(PinnedNodeGroup(name: "Choice", kind: "Selector"), enabled: true))
        #expect(try await migrated.records().first?.revisionID == revision)
    }

    @Test func logicalKeysAreUnambiguousAndBounded() throws {
        let first = NodeFavorite(group: "a/b", node: "c", kind: "VLESS")
        let second = NodeFavorite(group: "a", node: "b/c", kind: "VLESS")
        #expect(first.id != second.id)
        #expect(first.id != NodeFavorite(group: "a/b", node: "c", kind: "Trojan").id)
        let empty = NodeCollectionSnapshot(profileID: UUID())
        #expect(throws: NodeCollectionError.self) {
            try empty.applying(.favorite(NodeFavorite(group: "g", node: String(repeating: "x", count: 513), kind: "SS"), enabled: true))
        }
        let sorted = try empty.applying(.sort(group: "Choice", order: .latency))
        #expect(sorted.parentRevisionID == nil)
        #expect(sorted.revisionID != nil)
        #expect(try sorted.applying(.sort(group: "Choice", order: .configuration)).sortOrders.isEmpty)
    }

    @Test func delayOrderUsesMeasuredValuesAndPreservesUnknownAndTieOrder() {
        let names = ["Unknown", "B", "A", "Failed", "Same"]
        #expect(NodeDisplayOrder.indices(names: names, delays: ["B": 50, "A": 10, "Same": 50], order: .latency) == [2, 1, 4, 0, 3])
        #expect(NodeDisplayOrder.indices(names: names, delays: [:], order: .latency) == [0, 1, 2, 3, 4])
        #expect(NodeDisplayOrder.indices(names: ["Node 10", "Node 2", "Node 1"], delays: [:], order: .name) == [2, 1, 0])
    }
}
