import Foundation
import Testing
@testable import VeluneConfiguration

struct FrozenResourceRuleTests {
    private let providerID = String(repeating: "a", count: 64) + ".dat"
    @Test func requestsRejectUnsafeSearchWrongActionFieldsAndInvalidOffsets() throws {
        try ResourceRuleQuery(providerID: providerID, query: "域名").validate()
        for request in [ResourceRuleQuery(providerID: "../private"), ResourceRuleQuery(providerID: providerID, query: "\u{202e}"),
                        ResourceRuleQuery(providerID: providerID, query: String(repeating: "域", count: 86)),
                        ResourceRuleQuery(providerID: providerID, offset: -1), ResourceRuleQuery(providerID: providerID, limit: 33),
                        ResourceRuleQuery(providerID: providerID, memberIndex: 0),
                        ResourceRuleQuery(action: .text, providerID: providerID, memberIndex: 0)] {
            #expect(throws: PreparationCacheError.invalidEntry) { try request.validate() }
        }
        try ResourceRuleQuery(action: .text, providerID: providerID, limit: 0, memberIndex: 0).validate()
    }
    @Test func pagesRequireMatchingIdentityOriginalOrderAndCompletePagination() throws {
        let request = ResourceRuleQuery(providerID: providerID, limit: 1)
        let member = FrozenRuleMember(index: 2, preview: "domain.test", truncated: false, totalBytes: 11)
        let valid = FrozenRulePage(items: [member], total: 2, memberTotal: 4, nextOffset: 1)
        try FrozenRuleReply(schemaVersion: 1, providerID: providerID, page: valid, text: nil).validate(for: request)
        for page in [FrozenRulePage(items: [member], total: 2, memberTotal: 4, nextOffset: nil),
                     FrozenRulePage(items: [member], total: 2, memberTotal: 1, nextOffset: 1),
                     FrozenRulePage(items: [member, member], total: 2, memberTotal: 4, nextOffset: nil),
                     FrozenRulePage(items: [FrozenRuleMember(index: 0, preview: "a\u{202e}", truncated: true, totalBytes: 4)], total: 1, memberTotal: 1, nextOffset: nil)] {
            #expect(throws: PreparationCacheError.invalidEntry) { try FrozenRuleReply(schemaVersion: 1, providerID: providerID, page: page, text: nil).validate(for: request) }
        }
        #expect(throws: PreparationCacheError.invalidEntry) { try FrozenRuleReply(schemaVersion: 1, providerID: String(repeating: "b", count: 64) + ".dat", page: valid, text: nil).validate(for: request) }
        try FrozenRuleReply(schemaVersion: 1, providerID: providerID, page: FrozenRulePage(items: [], total: 0, memberTotal: 3, nextOffset: nil), text: nil).validate(for: request)
    }
    @Test func fullTextRequiresExactByteRangeAndEscapesInvisibleControls() throws {
        let request = ResourceRuleQuery(action: .text, providerID: providerID, offset: 3, limit: 0, memberIndex: 7)
        let text = FrozenRuleText(memberIndex: 7, offset: 3, totalBytes: 10, text: "域\u{202e}", nextOffset: 9)
        try FrozenRuleReply(schemaVersion: 1, providerID: providerID, page: nil, text: text).validate(for: request)
        #expect(text.displayText == "域\\u{202e}")
        for value in [FrozenRuleText(memberIndex: 8, offset: 3, totalBytes: 9, text: "域", nextOffset: 6),
                      FrozenRuleText(memberIndex: 7, offset: 3, totalBytes: 9, text: "域", nextOffset: nil),
                      FrozenRuleText(memberIndex: 7, offset: 3, totalBytes: 9, text: "域", nextOffset: 7)] {
            #expect(throws: PreparationCacheError.invalidEntry) { try FrozenRuleReply(schemaVersion: 1, providerID: providerID, page: nil, text: value).validate(for: request) }
        }
        let empty = ResourceRuleQuery(action: .text, providerID: providerID, limit: 0, memberIndex: 0)
        try FrozenRuleReply(schemaVersion: 1, providerID: providerID, page: nil, text: FrozenRuleText(memberIndex: 0, offset: 0, totalBytes: 0, text: "", nextOffset: nil)).validate(for: empty)
    }
    @Test func pointerCheckDetectsReplacementRemovalAndSourceMismatch() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = PreparedProfileCache(root: root), id = UUID(), sourceID = UUID(), source = Data("source".utf8)
        let old = try await cache.save(profileID: id, sourceRevisionID: sourceID, source: source, yaml: Data("rules: []".utf8), resources: [], catalog: nil, catalogAvailability: .unavailable)
        #expect(try await cache.isCurrent(profileID: id, sourceRevisionID: sourceID, source: source, snapshotRevisionID: old.snapshot.revisionID))
        let new = try await cache.save(profileID: id, sourceRevisionID: sourceID, source: source, yaml: Data("rules: [MATCH,DIRECT]".utf8), resources: [], catalog: nil, catalogAvailability: .unavailable)
        #expect(try await !cache.isCurrent(profileID: id, sourceRevisionID: sourceID, source: source, snapshotRevisionID: old.snapshot.revisionID))
        #expect(try await !cache.isCurrent(profileID: id, sourceRevisionID: UUID(), source: source, snapshotRevisionID: new.snapshot.revisionID))
        #expect(try await !cache.isCurrent(profileID: id, sourceRevisionID: sourceID, source: Data("other".utf8), snapshotRevisionID: new.snapshot.revisionID))
        try await cache.remove(profileID: id)
        #expect(try await !cache.isCurrent(profileID: id, sourceRevisionID: sourceID, source: source, snapshotRevisionID: new.snapshot.revisionID))
    }
}
