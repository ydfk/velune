import SwiftUI
import UniformTypeIdentifiers

struct DiagnosticDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.json] }
    let data: Data
    init(data: Data = Data()) { self.data = data }
    init(configuration: ReadConfiguration) throws {
        guard let bytes = configuration.file.regularFileContents else { throw TunnelMessageError.invalidMessage }
        // 只保留已验证的类型字段，不重新输出外部 JSON 的未知自由字段。
        data = try DiagnosticReport.decode(bytes).encoded()
    }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        _ = try DiagnosticReport.decode(data)
        let wrapper = FileWrapper(regularFileWithContents: data)
        var attributes = wrapper.fileAttributes
        attributes[FileAttributeKey.posixPermissions.rawValue] = 0o600
        wrapper.fileAttributes = attributes
        return wrapper
    }
}
