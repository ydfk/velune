#if DEBUG && targetEnvironment(simulator)
import Foundation

// 仅在显式开启且有合法隔离根目录的模拟器测试中读写合成密文。
enum SyntheticBackupFiles {
    static var enabled: Bool {
        ProcessInfo.processInfo.environment["VELUNE_UI_TEST_BACKUP"] == "1" &&
            UUID(uuidString: ProcessInfo.processInfo.environment["VELUNE_UI_TEST_ROOT"] ?? "") != nil
    }
    private static func root() throws -> URL {
        guard enabled, let id = UUID(uuidString: ProcessInfo.processInfo.environment["VELUNE_UI_TEST_ROOT"] ?? "") else { throw BackupError.invalidFile }
        return try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            .appendingPathComponent("Velune/UITests").appendingPathComponent(id.uuidString).appendingPathComponent("backup-tests")
    }
    static func fixture() throws -> URL {
        guard let encoded = ProcessInfo.processInfo.environment["VELUNE_UI_TEST_BACKUP_VECTOR"], encoded.utf8.count < BackupCipher.maximumFileBytes * 2,
              let data = Data(base64Encoded: encoded) else { throw BackupError.invalidFile }
        return try write(data, filename: "Interop fixture.velunebackup")
    }
    static func writeExport(_ data: Data) throws -> URL { try write(data, filename: "Velune test export.velunebackup") }
    private static func write(_ data: Data, filename: String) throws -> URL {
        _ = try BackupCipher.validatedHeader(data)
        let root = try root()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let file = root.appendingPathComponent(filename)
        try data.write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        return file
    }
}
#endif
