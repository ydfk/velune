import CoreTransferable
import SwiftUI
import UniformTypeIdentifiers

extension UTType {
    static var profileYAML: UTType { UTType(filenameExtension: "yaml", conformingTo: .text) ?? .plainText }
}
struct ProfileYAMLDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.profileYAML, .plainText] }
    let content: Data
    init(content: Data = Data()) { self.content = content }
    init(configuration: ReadConfiguration) throws {
        guard let bytes = configuration.file.regularFileContents else { throw ProfileLibraryError.invalidContent }
        try Self.validate(bytes); content = bytes
    }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        try Self.validate(content)
        let wrapper = FileWrapper(regularFileWithContents: content)
        var attributes = wrapper.fileAttributes
        attributes[FileAttributeKey.posixPermissions.rawValue] = 0o600
        wrapper.fileAttributes = attributes
        return wrapper
    }
    private static func validate(_ content: Data) throws {
        guard !content.isEmpty, content.count <= SnapshotReader.maximumSize else { throw ProfileLibraryError.invalidContent }
    }
}
struct YAMLShareItem: Transferable {
    let snapshot: ProfileYAMLExport
    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(exportedContentType: .profileYAML) { item in item.snapshot.content }
            .suggestedFileName { $0.snapshot.filename }
    }
}
