import Foundation

// 元数据接口与真正的下载计划分开，页面模型没有 URL、请求头或原始资源内容。
enum CoreResourceInventory {
    static func describe(source: Data, prepared: PreparedProfile?) async throws -> [PreparedResourceEntry] {
        guard !source.isEmpty, source.count <= SnapshotReader.maximumSize else { throw ResourcePreparationError.invalidResource }
        let frozen = prepared?.snapshot.yaml ?? Data()
        let result: (Int32, Data) = await Task.detached {
            var buffer = Data(repeating: 0, count: ResourceMetadataCatalog.maximumBytes)
            let capacity = Int32(buffer.count)
            let status = buffer.withUnsafeMutableBytes { output in
                source.withUnsafeBytes { raw in
                    frozen.withUnsafeBytes { compiled in
                        VeluneDescribeResources(raw.baseAddress!.assumingMemoryBound(to: CChar.self), Int32(raw.count),
                            compiled.baseAddress?.assumingMemoryBound(to: CChar.self), Int32(compiled.count),
                            output.baseAddress!.assumingMemoryBound(to: CChar.self), capacity)
                    }
                }
            }
            return (status, status > 0 ? Data(buffer.prefix(Int(status))) : Data())
        }.value
        try Task.checkCancellation()
        guard result.0 > 0 else { throw ResourcePreparationError.invalidResource }
        let catalog = try JSONDecoder().decode(ResourceMetadataCatalog.self, from: result.1)
        try catalog.validate(prepared: prepared != nil)
        let files = Dictionary(uniqueKeysWithValues: (prepared?.snapshot.resources ?? []).map { ($0.filename, $0) })
        let entries = catalog.providers.map { descriptor in
            PreparedResourceEntry(descriptor: descriptor, file: files[descriptor.id].map { ResourceFileSummary(byteCount: $0.content.count, digest: SnapshotReader.digest($0.content)) })
        }
        guard Set(files.keys) == Set(entries.filter { $0.file != nil }.map(\.id)) else { throw PreparationCacheError.invalidEntry }
        return entries
    }
}

extension CoreResourceInventory {
    static func failure(_ error: any Error) -> ProfileResourceFailure {
        if let failure = error as? ProfileResourceFailure { return failure }
        if error is CancellationError { return .cancelled }
        if let library = error as? ProfileLibraryError {
            switch library { case .revisionConflict: return .sourceChanged; case .notFound: return .notFound; default: return .unavailable }
        }
        if let resource = error as? ResourcePreparationError {
            switch resource {
            case .missingAttachment: return .missingAttachment
            case .unsupported, .geodataRequired: return .unsupported
            case .limitExceeded, .detailedLimitExceeded: return .limitExceeded
            case .invalidResource, .detailedInvalidResource: return .invalidResource
            }
        }
        if let attachment = error as? LocalResourceAttachmentError {
            switch attachment {
            case .revisionConflict: return .attachmentChanged
            case .exceedsLimit: return .limitExceeded
            case .invalidContent: return .invalidResource
            }
        }
        if let cache = error as? PreparationCacheError {
            switch cache {
            case .busy: return .busy
            case .exceedsLimit: return .limitExceeded
            case .invalidEntry, .corrupted, .missing, .versionMismatch: return .invalidResource
            }
        }
        if error is SubscriptionDownloadError || error is ResourceDownloadError { return .downloadFailed }
        if error is CoreProfileValidationError { return .invalidResource }
        return .unavailable
    }
}
