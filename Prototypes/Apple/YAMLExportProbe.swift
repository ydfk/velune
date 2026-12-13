import CoreTransferable
import Foundation
import UniformTypeIdentifiers

enum YAMLExportProbe {
    private struct Outcome: Encodable {
        let encoding: String
        let bytes: Int
        let digest: String
        let filename: String
        let transferableBytesExact: Bool
        let originalAndRoundTripExact: Bool
        let exportLeftSelectionAndJournalUnchanged: Bool
        let staleRevisionRejected: Bool
    }
    private struct Report: Encodable {
        let schemaVersion = 1
        let scope = "saved-yaml-export"
        let passed = true
        let cases: [Outcome]
    }
    static func verify(library: ProfileLibrary) async throws {
        let text = "# 原文 e\u{301}\r\nmixed-port: 7890\r\nrules: ['MATCH,DIRECT']\r\n"
        guard let little = text.data(using: .utf16LittleEndian), let big = text.data(using: .utf16BigEndian) else {
            throw ProfileLibraryError.invalidContent
        }
        var outcomes: [Outcome] = []
        for (encoding, original) in [("UTF8", Data([0xef, 0xbb, 0xbf]) + Data(text.utf8)),
                                     ("UTF16LE", Data([0xff, 0xfe]) + little), ("UTF16BE", Data([0xfe, 0xff]) + big)] {
            outcomes.append(try await verify(library: library, original: original, encoding: encoding))
        }
        let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let directory = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        try encoder.encode(Report(cases: outcomes)).write(to: directory.appendingPathComponent("yaml-export-probe-result.json"), options: .atomic)
    }
    private static func verify(library: ProfileLibrary, original: Data, encoding: String) async throws -> Outcome {
        let profile = try await library.importLocal(name: "导出验证-" + encoding + ".yaml", content: original)
        try await library.select(profile.id)
        let journal = try await library.pendingSyncChanges()
        let exported = try await library.yamlExport(profileID: profile.id, expectedRevisionID: profile.revisionID, expectedSource: .local)
        let transferred = try await YAMLShareItem(snapshot: exported).exported(as: .profileYAML)
        guard exported.content == original, transferred == original,
              try await library.selectedProfileID() == profile.id,
              try await library.pendingSyncChanges() == journal else { throw ProfileLibraryError.invalidContent }
        let restored = try await library.importLocal(name: "导出回读", content: transferred)
        guard try await library.content(for: restored.id) == original else { throw ProfileLibraryError.invalidContent }
        _ = try await library.editLocal(profile.id, content: Data("rules: ['MATCH,REJECT']\n".utf8))
        do {
            _ = try await library.yamlExport(profileID: profile.id, expectedRevisionID: profile.revisionID, expectedSource: .local)
            throw ProfileLibraryError.invalidContent
        } catch ProfileLibraryError.revisionConflict {}
        guard exported.content == original else { throw ProfileLibraryError.invalidContent }
        _ = try await library.remove(profile.id); _ = try await library.remove(restored.id)
        return Outcome(encoding: encoding, bytes: original.count, digest: exported.digest, filename: exported.filename,
            transferableBytesExact: true, originalAndRoundTripExact: true,
            exportLeftSelectionAndJournalUnchanged: true, staleRevisionRejected: true)
    }
}
