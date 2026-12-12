import Darwin
import Foundation
import Testing
@testable import VeluneConfiguration

struct LocalResourceFileReaderTests {
    @Test func readsOnlyChosenBoundedRegularFileAndRejectsEmptyOversizeLinkAndFIFO() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true); defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("chosen.yaml"), content = Data(repeating: 65, count: 128 * 1024 + 3)
        try content.write(to: file)
        #expect(try LocalResourceFileReader.read(file, maximumBytes: content.count) == content)
        #expect(throws: LocalResourceFileError.exceedsLimit) { try LocalResourceFileReader.read(file, maximumBytes: content.count - 1) }
        let empty = root.appendingPathComponent("empty"); try Data().write(to: empty)
        #expect(throws: LocalResourceFileError.invalidFile) { try LocalResourceFileReader.read(empty, maximumBytes: 10) }
        let link = root.appendingPathComponent("link"); try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
        #expect(throws: LocalResourceFileError.invalidFile) { try LocalResourceFileReader.read(link, maximumBytes: content.count) }
        let fifo = root.appendingPathComponent("fifo")
        #expect(fifo.path.withCString { mkfifo($0, 0o600) } == 0)
        #expect(throws: LocalResourceFileError.invalidFile) { try LocalResourceFileReader.read(fifo, maximumBytes: 10) }
        #expect(throws: LocalResourceFileError.invalidFile) { try LocalResourceFileReader.read(root, maximumBytes: 10) }
        #expect(throws: LocalResourceFileError.invalidFile) { try LocalResourceFileReader.read(URL(string: "https://example.invalid/file")!, maximumBytes: 10) }
    }
    @Test func cancelledReadCannotReturnSelectedBytes() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data("synthetic".utf8).write(to: file); defer { try? FileManager.default.removeItem(at: file) }
        let gate = LocalOperationGate()
        let operation = Task { await gate.hold(); return try await LocalResourceFileReader.readCancellable(file, maximumBytes: 100) }
        await gate.waitUntilHeld(); operation.cancel(); await gate.release()
        do { _ = try await operation.value; Issue.record("取消读取仍返回文件") } catch is CancellationError {}
    }
}
struct LocalResourceMutationTests {
    private func requirement(_ number: Int, path: String, maximum: Int = 100, kind: ResourceDescriptor.Kind = .rule) -> LocalResourceRequirement {
        LocalResourceRequirement(id: String(format: "%064x", number) + ".dat", kind: kind, name: "Name", relativePath: path, maximumSize: maximum)
    }
    @Test func singleReplacementPreservesOtherPathsAndReplacesAliasesTogether() throws {
        let a = requirement(1,path:"same.yaml"), alias = requirement(2,path:"same.yaml"), b = requirement(3,path:"other.yaml")
        let previous = [SnapshotResource(filename:a.id,content:Data("old".utf8)),SnapshotResource(filename:b.id,content:Data("keep".utf8))]
        let new = SnapshotResource(filename:alias.id,content:Data("new".utf8))
        let result = try LocalResourceRequirement.replacing(new,in:previous,requirements:[a,alias,b])
        #expect(result.count == 2 && result.contains(previous[1]) && result.contains(new) && !result.contains(previous[0]))
        #expect(try LocalResourceRequirement.matching(result,requirements:[a,alias,b],requireComplete:true).count == 2)
    }
    @Test func sharedPathUsesStrictestDeclaredLimitAndInvalidMetadataCannotClaimPrepared() throws {
        let first = requirement(1,path:"same",maximum:10), second = requirement(2,path:"same",maximum:3)
        #expect(throws: LocalResourceAttachmentError.invalidContent) {
            try LocalResourceRequirement.matching([SnapshotResource(filename:first.id,content:Data("four".utf8))],requirements:[first,second],requireComplete:false)
        }
        let binding = try LocalResourceAttachmentBinding(profileID:UUID(),sourceRevisionID:UUID(),source:Data("source".utf8))
        let empty = LocalResourceAttachmentState(binding:binding,storedRevisionID:nil,matchingRevisionID:nil,files:[])
        #expect(throws: LocalResourceAttachmentError.invalidContent) { try LocalResourceInventory(state:empty,requirements:[first],preparedRevisionID:UUID(),preparedAt:Date()).validate() }
        let id = UUID(), file = LocalResourceAttachmentFile(resourceID:first.id,byteCount:4,digest:String(repeating:"a",count:64))
        let oversized = LocalResourceAttachmentState(binding:binding,storedRevisionID:id,matchingRevisionID:id,files:[file])
        #expect(throws: LocalResourceAttachmentError.invalidContent) { try LocalResourceInventory(state:oversized,requirements:[first,second]).validate() }
    }
    @Test func replacingCorruptChosenInputCanReadOtherPathsWithoutDiscardingThem() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let binding = try LocalResourceAttachmentBinding(profileID:UUID(),sourceRevisionID:UUID(),source:Data("source".utf8))
        let store = LocalResourceAttachmentStore(root:root), a = requirement(1,path:"a"), b = requirement(2,path:"b")
        let original = [SnapshotResource(filename:a.id,content:Data("old".utf8)),SnapshotResource(filename:b.id,content:Data("keep".utf8))]
        let first = try await store.save(original,for:binding,replacing:nil)
        let path = root.appendingPathComponent("objects").appendingPathComponent(first.revisionID.uuidString).appendingPathComponent(a.id)
        try Data("bad".utf8).write(to:path)
        await #expect(throws: LocalResourceAttachmentError.invalidContent) { try await store.load(for:binding) }
        let retained = try #require(try await store.load(for:binding,excluding:[a.id]))
        #expect(retained.resources == [original[1]])
        let merged = try LocalResourceRequirement.replacing(SnapshotResource(filename:a.id,content:Data("fixed".utf8)),in:retained.resources,requirements:[a,b])
        let saved = try await store.save(merged,for:binding,replacing:first.revisionID)
        #expect(try await store.load(for:binding) == saved && saved.resources.contains(original[1]))
    }
}
private actor LocalOperationGate {
    private var continuation: CheckedContinuation<Void,Never>?
    private var waiter: CheckedContinuation<Void,Never>?
    func hold() async { await withCheckedContinuation { continuation = $0; waiter?.resume(); waiter = nil } }
    func waitUntilHeld() async { if continuation != nil { return }; await withCheckedContinuation { waiter = $0 } }
    func release() { continuation?.resume(); continuation = nil }
}
