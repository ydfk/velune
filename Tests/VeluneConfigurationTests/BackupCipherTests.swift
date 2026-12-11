import CryptoKit
import Darwin
import Foundation
import Testing
@testable import VeluneConfiguration

struct BackupCipherTests {
    private let password = "velune test fixture"
    private func vector() throws -> [String: String] {
        let url = try #require(Bundle.module.url(forResource: "backup-v1-vector", withExtension: "json"))
        return try JSONDecoder().decode([String: String].self, from: Data(contentsOf: url))
    }
    private func bytes(_ text: String) -> Data {
        var result = Data(), index = text.startIndex
        while index < text.endIndex {
            let end = text.index(index, offsetBy: 2)
            result.append(UInt8(text[index..<end], radix: 16)!); index = end
        }
        return result
    }
    @Test func independentGoVectorMatchesSystemDerivationAndFileEncryption() throws {
        let values = try vector(), file = bytes(values["fileHex"]!), plain = bytes(values["plaintextHex"]!)
        let key = try BackupKeyDerivation.derive(password: Data(password.utf8), salt: Data(0..<32))
        #expect(key.withUnsafeBytes { Data($0) } == bytes(values["keyHex"]!))
        #expect(try BackupCipher.open(file, password: password) == plain)
        #expect(try BackupCipher.seal(plain, password: password, salt: Data(0..<32), nonce: Data(160..<172)) == file)
        #expect(try BackupArchive.decode(plain).profiles.first?.name == "Interop fixture")
    }
    @Test func everyExportHasIndependentRandomMaterialAndNoVisibleSecrets() throws {
        let plain = Data("private-name https://fixture.invalid/?token=synthetic".utf8)
        let a = try BackupCipher.seal(plain, password: password), b = try BackupCipher.seal(plain, password: password)
        #expect(a != b && a[16..<48] != b[16..<48] && a[48..<60] != b[48..<60])
        #expect(a.range(of: plain) == nil)
        #expect(try BackupCipher.open(a, password: password) == plain)
    }
    @Test func wrongPasswordAndChangedCipherOrAuthenticatedMetadataFailAuthentication() throws {
        let original = bytes(try vector()["fileHex"]!)
        #expect(throws: BackupError.authenticationFailed) { try BackupCipher.open(original, password: "different secret phrase") }
        for index in [16, 48, 68, original.count - 1] {
            var modified = original; modified[index] ^= 1
            #expect(throws: BackupError.authenticationFailed) { try BackupCipher.open(modified, password: password) }
        }
    }
    @Test func malformedProtocolAndUnboundedKDFInputsAreRejectedBeforeDeriving() throws {
        let original = bytes(try vector()["fileHex"]!)
        for index in [8, 9, 10, 11, 12, 15] {
            var modified = original; modified[index] ^= 1
            #expect(throws: BackupError.unsupportedVersion) { try BackupCipher.open(modified, password: "") }
        }
        for file in [Data(), original.dropLast(), original + Data([0])] {
            #expect(throws: BackupError.invalidFile) { try BackupCipher.open(file, password: password) }
        }
        var wrongLength = original
        wrongLength.replaceSubrange(60..<68, with: Data(repeating: 255, count: 8))
        #expect(throws: BackupError.invalidFile) { try BackupCipher.open(wrongLength, password: password) }
    }
    @Test func passwordNormalizationPreservesWhitespaceAndEnforcesLimits() throws {
        #expect(try BackupKeyDerivation.passwordBytes("cafe\u{301} password here", creating: true) == BackupKeyDerivation.passwordBytes("café password here", creating: true))
        #expect(try BackupKeyDerivation.passwordBytes(" password here ", creating: true) != BackupKeyDerivation.passwordBytes("password here", creating: true))
        for value in ["", "short", String(repeating: "a", count: 1025)] {
            #expect(throws: BackupError.invalidPassphrase) { try BackupCipher.seal(Data([1]), password: value) }
        }
    }
    @Test func safeReaderRejectsLinksPipesDirectoriesAndOversizedSparseFiles() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("backup")
        let original = bytes(try vector()["fileHex"]!); try original.write(to: file)
        #expect(try BackupFileReader.read(file) == original)
        let link = root.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
        #expect(throws: BackupError.invalidFile) { try BackupFileReader.read(link) }
        let fifo = root.appendingPathComponent("pipe")
        #expect(fifo.path.withCString { mkfifo($0, 0o600) } == 0)
        #expect(throws: BackupError.invalidFile) { try BackupFileReader.read(fifo) }
        #expect(throws: BackupError.invalidFile) { try BackupFileReader.read(root) }
        #expect(throws: BackupError.invalidFile) { try BackupFileReader.read(URL(string: "file://remote.invalid/backup")!) }
        #expect(throws: BackupError.invalidFile) { try BackupFileAccess(url: link).read() }
        #expect(try BackupFileAccess(url: file).read() == original)
        let handle = try FileHandle(forWritingTo: file)
        try handle.truncate(atOffset: UInt64(BackupCipher.maximumFileBytes + 1)); try handle.close()
        #expect(throws: BackupError.limitExceeded) { try BackupFileReader.read(file) }
    }
    @Test func cancelledKeyDerivationNeverReturnsEncryptedFile() async throws {
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try BackupCipher.seal(Data([1]), password: password)
        }
        await #expect(throws: CancellationError.self) { try await task.value }
    }
}
