import SwiftUI
import UniformTypeIdentifiers

extension UTType {
    static let veluneBackup = UTType(exportedAs: "dev.velune.backup", conformingTo: .data)
}
struct BackupDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.veluneBackup] }
    let data: Data
    init(data: Data) { self.data = data }
    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents, data.count <= BackupCipher.maximumFileBytes else { throw BackupError.invalidFile }
        self.data = data
    }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        guard data.count >= BackupCipher.headerBytes + 17, data.count <= BackupCipher.maximumFileBytes else { throw BackupError.invalidFile }
        let wrapper = FileWrapper(regularFileWithContents: data)
        wrapper.fileAttributes = [FileAttributeKey.posixPermissions.rawValue: 0o600]
        return wrapper
    }
}
