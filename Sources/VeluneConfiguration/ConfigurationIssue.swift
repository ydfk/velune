import Foundation

public enum ConfigurationIssueFormatError: Error { case invalidReport }
public struct ConfigurationIssue: Error, Equatable, Sendable, LocalizedError {
    public enum Code: String, Decodable, Sendable {
        case yamlSyntax, yamlStructure, yamlType, multipleDocuments, yamlLimit, inputLimit, encoding
        case duplicateName, missingReference, ruleSyntax, coreRejected
    }
    public enum Section: String, Decodable, Sendable {
        case root, proxies, proxyGroups = "proxy-groups", rules
        var title: String {
            switch self { case .root: "原文"; case .proxies: "节点"; case .proxyGroups: "策略组"; case .rules: "规则" }
        }
    }
    public struct Position: Decodable, Equatable, Sendable {
        public enum Kind: String, Decodable, Sendable { case parser, entry }
        public let line: Int
        public let column: Int?
        public let kind: Kind
    }
    private struct Wire: Decodable {
        let schemaVersion: Int
        let sourceSHA256: String
        let code: Code
        let section: Section
        let index: Int?
        let position: Position?
    }
    public enum SourceScope: Equatable, Sendable { case submitted, downloaded }
    public let scope: SourceScope
    public let sourceSHA256: String
    public let code: Code
    public let section: Section
    public let index: Int?
    public let position: Position?
    public var errorDescription: String? { message(scope: scope) }
    private init(_ value: Wire, scope: SourceScope = .submitted) {
        self.scope = scope
        sourceSHA256 = value.sourceSHA256; code = value.code; section = value.section
        index = value.index; position = value.position
    }
    public func scoped(_ scope: SourceScope) -> Self {
        Self(Wire(schemaVersion: 1, sourceSHA256: sourceSHA256, code: code, section: section, index: index, position: position), scope: scope)
    }
    public func sourceRange(in source: String) -> Range<String.Index>? {
        guard scope == .submitted, matches(Data(source.utf8)), let position else { return nil }
        let scalars = source.unicodeScalars
        var start = scalars.startIndex, cursor = start, line = 1
        while cursor < scalars.endIndex {
            let value = scalars[cursor]
            if [10, 13, 0x85, 0x2028, 0x2029].contains(value.value) {
                if line == position.line { return start..<cursor }
                cursor = scalars.index(after: cursor)
                if value.value == 13, cursor < scalars.endIndex, scalars[cursor].value == 10 { cursor = scalars.index(after: cursor) }
                start = cursor; line += 1
            } else { cursor = scalars.index(after: cursor) }
        }
        return line == position.line ? start..<scalars.endIndex : nil
    }
    public func matches(_ source: Data) -> Bool { sourceSHA256 == SnapshotReader.digest(source) }
    public static func decode(_ data: Data, source: Data) throws -> Self {
        do {
            guard !data.isEmpty, data.count <= 16 * 1024, !source.isEmpty, source.count <= SnapshotReader.maximumSize,
                  let fields = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  Set(fields.keys).isSubset(of: ["schemaVersion", "sourceSHA256", "code", "section", "index", "position"]) else {
                throw ConfigurationIssueFormatError.invalidReport
            }
            if let fields = fields["position"] as? [String: Any] {
                guard Set(fields.keys).isSubset(of: ["line", "column", "kind"]) else { throw ConfigurationIssueFormatError.invalidReport }
            }
            let wire = try JSONDecoder().decode(Wire.self, from: data)
            guard wire.schemaVersion == 1, wire.sourceSHA256 == SnapshotReader.digest(source) else { throw ConfigurationIssueFormatError.invalidReport }
            let indexed = [Code.duplicateName, .missingReference, .ruleSyntax].contains(wire.code)
            if indexed {
                guard let index = wire.index, (0..<100_000).contains(index) else { throw ConfigurationIssueFormatError.invalidReport }
                let valid = wire.code == .duplicateName ? [Section.proxies, .proxyGroups] : wire.code == .ruleSyntax ? [.rules] : [.proxyGroups, .rules]
                guard valid.contains(wire.section), wire.position?.kind != .parser else { throw ConfigurationIssueFormatError.invalidReport }
            } else {
                guard wire.section == .root, wire.index == nil else { throw ConfigurationIssueFormatError.invalidReport }
                if [.coreRejected, .yamlLimit, .inputLimit, .encoding].contains(wire.code) {
                    guard wire.position == nil else { throw ConfigurationIssueFormatError.invalidReport }
                }
                if [.yamlStructure, .multipleDocuments].contains(wire.code) {
                    guard wire.position?.kind != .parser else { throw ConfigurationIssueFormatError.invalidReport }
                }
                if [.yamlSyntax, .yamlType].contains(wire.code) {
                    guard wire.position?.kind != .entry, wire.position?.column == nil else { throw ConfigurationIssueFormatError.invalidReport }
                }
            }
            if let position = wire.position {
                guard let text = String(data: source, encoding: .utf8) else { throw ConfigurationIssueFormatError.invalidReport }
                let lines = text.replacingOccurrences(of: "\r\n", with: "\n")
                    .replacingOccurrences(of: "\r", with: "\n").replacingOccurrences(of: "\u{85}", with: "\n")
                    .replacingOccurrences(of: "\u{2028}", with: "\n").replacingOccurrences(of: "\u{2029}", with: "\n")
                    .components(separatedBy: "\n")
                guard position.line > 0, position.line <= lines.count else { throw ConfigurationIssueFormatError.invalidReport }
                if let column = position.column {
                    guard column > 0, column <= lines[position.line - 1].unicodeScalars.count + 1 else { throw ConfigurationIssueFormatError.invalidReport }
                } else if position.kind == .entry { throw ConfigurationIssueFormatError.invalidReport }
            }
            return Self(wire)
        } catch { throw ConfigurationIssueFormatError.invalidReport }
    }
    public func message(scope: SourceScope) -> String {
        let source = scope == .downloaded ? "下载的新原文" : "提交的原文"
        let reason: String
        switch code {
        case .yamlSyntax: reason = "YAML 语法有误，请检查缩进、括号和引号"
        case .yamlStructure: reason = "顶层需要 YAML 映射"
        case .yamlType: reason = "字段类型或重复键未通过检查"
        case .multipleDocuments: reason = "只能包含一份 YAML 文档"
        case .yamlLimit, .inputLimit: reason = "超过配置或 YAML 展开容量限制"
        case .encoding: reason = "需要不含空字符的 UTF-8 文本"
        case .duplicateName: reason = "存在重复或保留名称，请检查对应配置项"
        case .missingReference: reason = "引用的目标或资源不存在或不适用于此处，请检查对应配置项"
        case .ruleSyntax: reason = "规则格式不完整，请检查目标与规则写法"
        case .coreRejected: return "\(source)未通过内核检查，未获得可确认的位置。请检查节点参数、DNS 和规则。"
        }
        var location = ""
        if let position {
            location = position.kind == .parser ? "解析器报告第 \(position.line) 行附近。" : "对应项位于第 \(position.line) 行、第 \(position.column ?? 1) 列附近。"
        } else { location = "未获得可确认的位置。" }
        let item = index.map { "\(section.title)第 \($0 + 1) 项：" } ?? ""
        return "\(source)：\(item)\(reason)。\(location)"
    }
}
