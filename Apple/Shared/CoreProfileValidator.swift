import Foundation

enum CoreProfileValidationError: Error, LocalizedError {
    case invalidConfiguration, resourcesRequired, busy

    var errorDescription: String? {
        switch self {
        case .invalidConfiguration: return "配置无法通过内核检查，请检查 YAML、节点和规则引用。"
        case .resourcesRequired: return "这份配置需要 provider 资源，请先完成资源准备。"
        case .busy: return "内核正在处理其他操作，请稍后重试。"
        }
    }
}

actor CoreProfileValidator: ProfileValidating {
    private let directory: URL

    init(directory: URL) throws {
        self.directory = directory
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }

    func validate(_ content: Data) async throws {
        guard !content.isEmpty, content.count <= SnapshotReader.maximumSize else {
            throw CoreProfileValidationError.invalidConfiguration
        }
        let path = directory.path
        let result = await Task.detached {
            content.withUnsafeBytes { buffer in
                path.withCString { directory in
                    VeluneValidateConfiguration(
                        buffer.baseAddress!.assumingMemoryBound(to: CChar.self), Int32(buffer.count), directory
                    )
                }
            }
        }.value
        switch result {
        case 0: return
        case 3: throw CoreProfileValidationError.busy
        case 8: throw CoreProfileValidationError.resourcesRequired
        default: throw CoreProfileValidationError.invalidConfiguration
        }
    }
}
