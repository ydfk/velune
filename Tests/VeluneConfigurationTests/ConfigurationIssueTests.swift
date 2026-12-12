import Foundation
import Testing
@testable import VeluneConfiguration

struct ConfigurationIssueTests {
    private func payload(_ source: Data, code: String = "missingReference", section: String = "rules",
                         index: Int? = 0, position: [String: Any]? = ["line": 2, "column": 3, "kind": "entry"]) throws -> [String: Any] {
        var fields: [String: Any] = ["schemaVersion": 1, "sourceSHA256": SnapshotReader.digest(source), "code": code, "section": section]
        if let index { fields["index"] = index }; if let position { fields["position"] = position }
        return fields
    }
    private func decode(_ fields: [String: Any], source: Data) throws -> ConfigurationIssue {
        try ConfigurationIssue.decode(JSONSerialization.data(withJSONObject: fields), source: source)
    }
    @Test func sourceIdentityPositionAndCandidateScopeAreExplicit() throws {
        let source = Data("rules:\n - MATCH,Missing\n".utf8)
        let issue = try decode(payload(source), source: source)
        #expect(issue.matches(source) && issue.position?.line == 2 && issue.index == 0)
        #expect(!issue.matches(Data("other".utf8)))
        #expect(issue.message(scope: .submitted).contains("第 2 行"))
        #expect(issue.message(scope: .downloaded).hasPrefix("下载的新原文"))
        #expect(!issue.message(scope: .submitted).contains("Missing"))
    }
    @Test func rejectsWrongSourceUnknownFieldsAndInvalidSchemaOrEnums() throws {
        let source = Data("rules:\n - MATCH,Missing\n".utf8), base = try payload(source)
        for pair: (String, Any) in [("schemaVersion", 2), ("sourceSHA256", String(repeating: "0", count: 64)),
                                    ("code", "rawError"), ("section", "private-source-marker"), ("message", "private-source-marker")] {
            var fields = base; fields[pair.0] = pair.1
            #expect(throws: ConfigurationIssueFormatError.self) { try decode(fields, source: source) }
        }
        #expect(throws: ConfigurationIssueFormatError.self) { try decode(base, source: Data("different".utf8)) }
    }
    @Test func validatesScalarColumnsCRLFAndAllYamlLineBreaks() throws {
        for lineBreak in ["\r\n", "\r", "\n", "\u{85}", "\u{2028}", "\u{2029}"] {
            let source = Data(("a:" + lineBreak + "😀中").utf8)
            let good = try payload(source, position: ["line": 2, "column": 3, "kind": "entry"])
            #expect(try decode(good, source: source).position?.column == 3)
            for position: [String: Any] in [["line": 3, "column": 1, "kind": "entry"],
                                            ["line": 2, "column": 4, "kind": "entry"],
                                            ["line": 0, "column": 1, "kind": "entry"],
                                            ["line": 2, "kind": "entry"],
                                            ["line": 2, "column": 1, "kind": "entry", "snippet": "private"]] {
                #expect(throws: ConfigurationIssueFormatError.self) { try decode(payload(source, position: position), source: source) }
            }
        }
    }
    @Test func rejectsContradictoryCodeSectionIndexAndPosition() throws {
        let source = Data("rules:\n - MATCH,DIRECT\n".utf8)
        for fields in [
            try payload(source, code: "coreRejected", section: "root", index: nil),
            try payload(source, code: "ruleSyntax", section: "proxy-groups"),
            try payload(source, index: -1), try payload(source, index: 100_000),
            try payload(source, index: nil),
            try payload(source, position: ["line": 2, "kind": "parser"])
        ] { #expect(throws: ConfigurationIssueFormatError.self) { try decode(fields, source: source) } }
    }
    @Test func parserOnlyLineAndUnknownLocationNeverInventColumn() throws {
        let source = Data("rules: [\n".utf8)
        let parser = try decode(payload(source, code: "yamlSyntax", section: "root", index: nil, position: ["line": 1, "kind": "parser"]), source: source)
        #expect(parser.position?.column == nil && parser.message(scope: .submitted).contains("解析器报告"))
        let unknown = try decode(payload(source, code: "coreRejected", section: "root", index: nil, position: nil), source: source)
        #expect(unknown.position == nil && unknown.message(scope: .submitted).contains("未获得可确认的位置"))
        #expect(!unknown.message(scope: .submitted).contains("第 1 行"))
    }

    @Test func sourceLineRangesPreserveOriginalBreaksAndUnicodeIndices() throws {
        for lineBreak in ["\r\n", "\r", "\n", "\u{85}", "\u{2028}", "\u{2029}"] {
            let text = "first" + lineBreak + "😀e\u{301}中" + lineBreak + "last"
            let source = Data(text.utf8)
            let issue = try decode(payload(source, code: "yamlSyntax", section: "root", index: nil,
                                          position: ["line": 2, "kind": "parser"]), source: source)
            let range = try #require(issue.sourceRange(in: text))
            #expect(String(text[range]) == "😀e\u{301}中")
            #expect(issue.sourceRange(in: text + "changed") == nil)
        }
    }
    @Test func emptyFinalSourceLineProducesAnInsertionRange() throws {
        let text = "rules: []\n", source = Data(text.utf8)
        let issue = try decode(payload(source, code: "yamlSyntax", section: "root", index: nil,
                                      position: ["line": 2, "kind": "parser"]), source: source)
        let range = try #require(issue.sourceRange(in: text))
        #expect(range.isEmpty && range.lowerBound == text.endIndex)
    }
    @Test func downloadedScopeCannotSelectEvenIdenticalDisplayedBytes() throws {
        let text = "rules:\n - MATCH,Missing\n", source = Data(text.utf8)
        let issue = try decode(payload(source), source: source).scoped(.downloaded)
        #expect(issue.matches(source) && issue.sourceRange(in: text) == nil)
        #expect(issue.errorDescription?.hasPrefix("下载的新原文") == true)
    }

}
