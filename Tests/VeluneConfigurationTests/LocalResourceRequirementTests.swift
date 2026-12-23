import Foundation
import Testing
@testable import VeluneConfiguration

struct LocalResourceRequirementTests {
    private func requirement(id: Int = 1, path: String = "rules/local.yaml", maximum: Int = 1024, kind: ResourceDescriptor.Kind = .rule) -> LocalResourceRequirement {
        LocalResourceRequirement(id: String(format: "%064x", id) + ".dat", kind: kind, name: "Local", relativePath: path, maximumSize: maximum)
    }
    private func resource(id: Int = 1, content: String = "test") -> SnapshotResource {
        SnapshotResource(filename: String(format: "%064x", id) + ".dat", content: Data(content.utf8))
    }
    @Test func onlyNormalizedRelativePathsAndBoundedNamesAreAccepted() throws {
        try requirement().validate()
        try requirement(path: "规则/本地.yaml").validate()
        for path in ["", "/private/file", "../file", "a/../file", "./file", "a//file", "a/./file", "a\\file", "a/", "a\nfile", "a\u{202e}file", String(repeating: "a", count: 4097)] {
            #expect(throws: LocalResourceAttachmentError.invalidContent) { try requirement(path: path).validate() }
        }
        let invalid = LocalResourceRequirement(id: "../escape", kind: .rule, name: "Local", relativePath: "safe", maximumSize: 1)
        #expect(throws: LocalResourceAttachmentError.invalidContent) { try invalid.validate() }
    }
    @Test func duplicateDeclarationsAndPlatformSizeLimitsAreRejected() throws {
        #expect(throws: LocalResourceAttachmentError.invalidContent) { try LocalResourceRequirement.validate([requirement(),requirement()]) }
        #expect(throws: LocalResourceAttachmentError.invalidContent) { try requirement(maximum: 0).validate() }
        #expect(throws: LocalResourceAttachmentError.invalidContent) { try requirement(maximum: SnapshotReader.maximumSize + 1, kind: .proxy).validate() }
        #expect(throws: LocalResourceAttachmentError.invalidContent) { try requirement(maximum: SnapshotResources.maximumFileSize + 1).validate() }
        #expect(throws: LocalResourceAttachmentError.invalidContent) { try LocalResourceRequirement.validate((0...SnapshotResources.maximumCount).map { requirement(id: $0) }) }
    }
    @Test func explicitIdentifiersMatchRequiredPathsAndMissingOrExtraInputFails() throws {
        let requirements = [requirement(),requirement(id: 2,path: "other.yaml")]
        #expect(try LocalResourceRequirement.matching([resource()], requirements: requirements, requireComplete: false) == ["rules/local.yaml":Data("test".utf8)])
        #expect(throws: ProfileResourceFailure.missingAttachment) { try LocalResourceRequirement.matching([resource()], requirements: requirements, requireComplete: true) }
        #expect(throws: LocalResourceAttachmentError.invalidContent) { try LocalResourceRequirement.matching([resource(id: 3)], requirements: requirements, requireComplete: false) }
        #expect(throws: LocalResourceAttachmentError.invalidContent) { try LocalResourceRequirement.matching([resource(),resource()], requirements: requirements, requireComplete: false) }
        #expect(throws: LocalResourceAttachmentError.invalidContent) { try LocalResourceRequirement.matching([resource(content:"12345")], requirements: [requirement(maximum: 4)], requireComplete: false) }
    }
    @Test func sharedNormalizedPathHasOneExplicitByteValue() throws {
        let requirements = [requirement(),requirement(id: 2)]
        #expect(try LocalResourceRequirement.matching([resource()], requirements: requirements, requireComplete: true).count == 1)
        #expect(try LocalResourceRequirement.matching([resource(),resource(id: 2)], requirements: requirements, requireComplete: true).count == 1)
        #expect(throws: LocalResourceAttachmentError.invalidContent) {
            try LocalResourceRequirement.matching([resource(),resource(id: 2,content:"different")], requirements: requirements, requireComplete: true)
        }
    }
}

struct LocalResourceIdentityTests {
    @Test func boundedMetadataIdentityDoesNotReplaceFullByteVerification() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = LocalResourceAttachmentStore(root: root)
        let binding = try LocalResourceAttachmentBinding(profileID: UUID(), sourceRevisionID: UUID(), source: Data("source".utf8))
        let resource = SnapshotResource(filename:String(repeating:"a",count:64)+".dat",content:Data("payload".utf8))
        let empty = try await store.inspect(for: binding)
        #expect(empty.matchingRevisionID == nil && empty.storedRevisionID == nil && empty.files.isEmpty)
        let saved = try await store.save([resource],for:binding,replacing:nil)
        let state = try await store.inspect(for:binding)
        #expect(state.matchingRevisionID == saved.revisionID && state.files.first?.byteCount == 7)
        let changed = try LocalResourceAttachmentBinding(profileID:binding.profileID,sourceRevisionID:UUID(),source:Data("source".utf8))
        let foreign = try await store.inspect(for:changed)
        #expect(foreign.storedRevisionID == saved.revisionID && foreign.matchingRevisionID == nil && foreign.files.isEmpty)
        let file = root.appendingPathComponent("objects").appendingPathComponent(saved.revisionID.uuidString).appendingPathComponent(resource.filename)
        try Data("corrupt".utf8).write(to:file)
        #expect(try await store.isCurrent(binding,revisionID:saved.revisionID))
        await #expect(throws: LocalResourceAttachmentError.invalidContent) { try await store.load(for:binding) }
    }
    @Test func compareAndRemoveRejectsOldOrForeignIdentity() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let store = LocalResourceAttachmentStore(root:root)
        let binding = try LocalResourceAttachmentBinding(profileID:UUID(),sourceRevisionID:UUID(),source:Data("source".utf8))
        let resource = SnapshotResource(filename:String(repeating:"a",count:64)+".dat",content:Data("payload".utf8))
        let saved = try await store.save([resource],for:binding,replacing:nil)
        let foreign = try LocalResourceAttachmentBinding(profileID:binding.profileID,sourceRevisionID:UUID(),source:Data("source".utf8))
        await #expect(throws: LocalResourceAttachmentError.revisionConflict) { try await store.remove(binding:binding,expectedRevisionID:UUID()) }
        await #expect(throws: LocalResourceAttachmentError.revisionConflict) { try await store.remove(binding:foreign,expectedRevisionID:saved.revisionID) }
        #expect(try await store.load(for:binding) == saved)
        try await store.remove(binding:binding,expectedRevisionID:saved.revisionID)
        #expect(try await store.isCurrent(binding,revisionID:nil))
    }
}
