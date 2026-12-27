import Foundation
import Testing
@testable import VeluneConfiguration

struct RuntimeResourceStagerTests {
    private func workspace() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
    private var geoName: String { SnapshotReader.digest(Data("geodata\0geosite".utf8)) + ".dat" }

    @Test func stagesOnlyGeoBytesWithPrivatePermissionsAndRejectsOverwrite() throws {
        let root = try workspace()
        defer { try? FileManager.default.removeItem(at: root) }
        let data = Data(repeating: 5, count: 131089)
        let resources = [SnapshotResource(filename: geoName, content: data),
            SnapshotResource(filename: String(repeating: "a", count: 64) + ".dat", content: Data([9]))]
        try RuntimeResourceStager.stage(resources, in: root)
        let directory = root.appendingPathComponent("resources")
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path) == [geoName])
        let file = directory.appendingPathComponent(geoName)
        #expect(try Data(contentsOf: file) == data)
        let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
        #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
        #expect(throws: SnapshotError.revisionCollision) { try RuntimeResourceStager.stage(resources, in: root) }
        #expect(try Data(contentsOf: file) == data)
    }

    @Test func extensionLocationsComeFromVerifiedSnapshotAndStreamExactBytes() async throws {
        let root = try workspace(), runtime = try workspace()
        defer { try? FileManager.default.removeItem(at: root); try? FileManager.default.removeItem(at: runtime) }
        let geo = Data(repeating: 7, count: 3 * 65536 + 17)
        let providerName = String(repeating: "b", count: 64) + ".dat"
        let snapshot = RuntimeSnapshot(profileID: UUID(), yaml: Data("frozen".utf8), resources: [
            SnapshotResource(filename: geoName, content: geo),
            SnapshotResource(filename: providerName, content: Data([1, 2, 3]))])
        let store = SnapshotStore(container: root)
        try await store.saveCandidate(snapshot); try await store.activate(snapshot.revisionID)
        let configuration = try SnapshotReader.activeConfiguration(in: root)
        #expect(configuration.runtimeResources.count == 1)
        let location = try #require(configuration.runtimeResources.first)
        #expect(location.filename == geoName && location.byteCount == geo.count && location.digest == SnapshotReader.digest(geo))
        try RuntimeResourceStager.stage(configuration.runtimeResources, in: runtime)
        #expect(try Data(contentsOf: runtime.appendingPathComponent("resources/" + geoName)) == geo)
        let provider = SnapshotReader.snapshotDirectory(snapshot.revisionID, in: root).appendingPathComponent("resources/" + providerName)
        try Data([1, 2, 4]).write(to: provider)
        #expect(throws: SnapshotError.contentMismatch) { try SnapshotReader.activeConfiguration(in: root) }
    }

    @Test func tamperedAndLinkedSourceCannotPublishStagedDatabase() throws {
        let root = try workspace(), runtime = try workspace()
        defer { try? FileManager.default.removeItem(at: root); try? FileManager.default.removeItem(at: runtime) }
        let source = root.appendingPathComponent(geoName), original = Data(repeating: 1, count: 131073)
        try original.write(to: source)
        let location = SnapshotResourceLocation(filename: geoName, source: source, byteCount: original.count, digest: SnapshotReader.digest(original))
        try Data(repeating: 2, count: original.count).write(to: source)
        #expect(throws: SnapshotError.contentMismatch) { try RuntimeResourceStager.stage([location], in: runtime) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: runtime.appendingPathComponent("resources").path).isEmpty)
        let outside = root.appendingPathComponent("outside")
        try original.write(to: outside); try FileManager.default.removeItem(at: source)
        try FileManager.default.createSymbolicLink(at: source, withDestinationURL: outside)
        #expect(throws: SnapshotError.contentMismatch) { try RuntimeResourceStager.stage([location], in: runtime) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: runtime.appendingPathComponent("resources").path).isEmpty)
    }

    @Test func geoMetadataBindsCanonicalNameToIdentifierWithoutProviderCounts() throws {
        let id = geoName
        func descriptor(name: String = "GeoSite.dat", format: String = "dat", count: Int? = nil) -> ResourceDescriptor {
            ResourceDescriptor(id: id, kind: .geodata, name: name, sourceType: .http, format: format, behavior: "", declaredInlineCount: nil, preparedPayloadCount: count)
        }
        for prepared in [false, true] { try ResourceMetadataCatalog(schemaVersion: 1, providers: [descriptor()]).validate(prepared: prepared) }
        #expect(!descriptor(name: "GeoIP.dat").isValid)
        #expect(!descriptor(format: "yaml").isValid)
        #expect(!descriptor(count: 10).isValid)
        let inventory = ProfileResourceInventory(profileID: UUID(), sourceRevisionID: UUID(), preparedRevisionID: UUID(),
            preparedAt: Date(), preparedYAMLDigest: String(repeating: "a", count: 64),
            entries: [PreparedResourceEntry(descriptor: descriptor(), file: ResourceFileSummary(byteCount: 16, digest: String(repeating: "b", count: 64)))])
        try inventory.validate()
    }

    @Test func posixStreamingHandlesMultiMegabyteResourceAndRejectsSymlinkAndMismatch() async throws {
        let root = try workspace(), runtime = try workspace()
        defer { try? FileManager.default.removeItem(at: root); try? FileManager.default.removeItem(at: runtime) }
        // 构造 4 MiB + 19 字节非对齐合成资源，覆盖多轮 64 KiB POSIX read/write 与短尾块。
        let byteCount = 4 * 1024 * 1024 + 19
        var large = Data(count: byteCount)
        large.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            for i in 0..<byteCount {
                base[i] = UInt8(truncatingIfNeeded: i &* 31 &+ 7)
            }
        }
        let expectedDigest = SnapshotReader.digest(large)
        let snapshot = RuntimeSnapshot(profileID: UUID(), yaml: Data("frozen-large".utf8), resources: [
            SnapshotResource(filename: geoName, content: large)
        ])
        let store = SnapshotStore(container: root)
        try await store.saveCandidate(snapshot)
        try await store.activate(snapshot.revisionID)

        let configuration = try SnapshotReader.activeConfiguration(in: root)
        let location = try #require(configuration.runtimeResources.first)
        #expect(location.byteCount == byteCount && location.digest == expectedDigest)

        try RuntimeResourceStager.stage(configuration.runtimeResources, in: runtime)
        let stagedFile = runtime.appendingPathComponent("resources/" + geoName)
        let stagedData = try Data(contentsOf: stagedFile)
        #expect(stagedData.count == byteCount && SnapshotReader.digest(stagedData) == expectedDigest)

        // 篡改单字节后校验必须拒绝。
        let originalFile = SnapshotReader.snapshotDirectory(snapshot.revisionID, in: root).appendingPathComponent("resources/" + geoName)
        let handle = try FileHandle(forWritingTo: originalFile)
        try handle.seek(toOffset: UInt64(byteCount / 2))
        try handle.write(contentsOf: Data([stagedData[byteCount / 2] ^ 0xFF]))
        try handle.close()
        #expect(throws: SnapshotError.contentMismatch) { try SnapshotReader.activeConfiguration(in: root) }

        // 替换为符号链接后校验必须抛 invalidManifest。
        let outside = root.appendingPathComponent("outside-large.dat")
        try large.write(to: outside)
        try FileManager.default.removeItem(at: originalFile)
        try FileManager.default.createSymbolicLink(at: originalFile, withDestinationURL: outside)
        #expect(throws: SnapshotError.invalidManifest) { try SnapshotReader.activeConfiguration(in: root) }
    }
}
