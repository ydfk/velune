import Foundation

struct PreparedConfiguration: Sendable {
    let yaml: Data
    let resources: [SnapshotResource]

    static func compatibilityNotice(_ yaml: Data) -> String? {
        let prefix = "# velune-skipped-url-regex: "
        guard yaml.starts(with: prefix.utf8),
              let count = Int(String(decoding: yaml.prefix(64).dropFirst(prefix.utf8.count).prefix { $0 != 10 }, as: UTF8.self)),
              count > 0 else { return nil }
        return "当前内核不支持 URL-REGEX，运行时跳过 \(count) 条规则。这些请求将继续匹配后续规则，原文已保留。"
    }
}

private struct CoreResourcePlan: Decodable {
    struct Request: Decodable, Equatable {
        let filename: String
        let kind: String
        let name: String
        let type: String
        let source: String
        let headers: [String: [String]]
        let maximumSize: Int
    }
    let schemaVersion: Int
    let resources: [Request]
}

enum ResourcePreparationError: Error, LocalizedError {
    case unsupported, geodataRequired, missingAttachment, invalidResource, limitExceeded

    var errorDescription: String? {
        switch self {
        case .unsupported: return "此资源格式或下载路由尚未支持。可使用 YAML 节点资源，以及 YAML/text 或 domain/ipcidr MRS 规则资源。"
        case .geodataRequired: return "这份配置需要 Geo 数据库，数据库资源准备尚未完成。"
        case .missingAttachment: return "配置引用了本地资源，请同时导入对应的资源文件。"
        case .invalidResource: return "资源无法通过检查，已保留原来的配置。"
        case .limitExceeded: return "配置与资源超过当前容量限制，请减少资源后重试。"
        }
    }
}

// 每次准备使用独立工作目录；跨 await 重入时不会覆盖另一份候选资源。
actor CoreConfigurationPreparer {
    private let directory: URL
    private let fetcher: any ResourceFetching

    init(directory: URL, fetcher: any ResourceFetching = SubscriptionDownloader()) throws {
        self.directory = directory
        self.fetcher = fetcher
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }

    func localResourceRequirements(_ content: Data) async throws -> [LocalResourceRequirement] {
        guard !content.isEmpty, content.count <= SnapshotReader.maximumSize else { throw CoreProfileValidationError.invalidConfiguration }
        try Task.checkCancellation()
        let data = try await Self.callCore(content, workspace: nil)
        let plan = try JSONDecoder().decode(CoreResourcePlan.self, from: data)
        guard plan.schemaVersion == 1, plan.resources.count <= SnapshotResources.maximumCount,
              Set(plan.resources.map(\.filename)).count == plan.resources.count else { throw ResourcePreparationError.invalidResource }
        let requirements = try plan.resources.filter { $0.type == "file" }.map { request in
            guard let kind = ResourceDescriptor.Kind(rawValue: request.kind) else { throw ResourcePreparationError.invalidResource }
            return LocalResourceRequirement(id: request.filename, kind: kind, name: request.name,
                                            relativePath: request.source, maximumSize: request.maximumSize)
        }
        try LocalResourceRequirement.validate(requirements)
        try Task.checkCancellation()
        return requirements
    }

    // 恢复只校验原文与资源清单，不下载 provider，也不建立运行配置。
    func validateForOfflineRestore(_ content: Data) async throws -> BackupValidationResult {
        guard !content.isEmpty, content.count <= SnapshotReader.maximumSize else { throw CoreProfileValidationError.invalidConfiguration }
        try Task.checkCancellation()
        let data = try await Self.callCore(content, workspace: nil)
        let plan = try JSONDecoder().decode(CoreResourcePlan.self, from: data)
        guard plan.schemaVersion == 1, plan.resources.count <= SnapshotResources.maximumCount,
              Set(plan.resources.map(\.filename)).count == plan.resources.count else { throw ResourcePreparationError.invalidResource }
        if !plan.resources.isEmpty { return .needsResources }
        _ = try await prepare(content)
        return .ready
    }

    func prepare(_ content: Data, localResources: [String: Data] = [:]) async throws -> PreparedConfiguration {
        guard !content.isEmpty, content.count <= SnapshotReader.maximumSize else { throw CoreProfileValidationError.invalidConfiguration }
        try Task.checkCancellation()
        var requests = try Self.decodePlan(await Self.callCore(content, workspace: nil)).resources
        let workspace = directory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: workspace) }
        let resourceDirectory = workspace.appendingPathComponent("resources", isDirectory: true)
        try FileManager.default.createDirectory(at: resourceDirectory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        var resources: [SnapshotResource] = [], downloaded: [String: CoreResourcePlan.Request] = [:]
        var total = 0
        for phase in 0..<2 {
            let pending = try requests.filter { request in
                if let previous = downloaded[request.filename] {
                    guard previous == request else { throw ResourcePreparationError.invalidResource }
                    return false
                }
                if request.type == "file", localResources[request.source] == nil { throw ResourcePreparationError.missingAttachment }
                return true
            }
            guard resources.count + pending.count <= SnapshotResources.maximumCount else { throw ResourcePreparationError.limitExceeded }
            for start in stride(from: 0, to: pending.count, by: 4) {
                try Task.checkCancellation()
                let batch = pending[start...].prefix(4)
                let contents = try await fetchBatch(batch, localResources: localResources)
                for (request, resource) in zip(batch, contents) {
                    try Task.checkCancellation()
                    guard !resource.isEmpty, resource.count <= request.maximumSize,
                          resource.count <= SnapshotResources.maximumTotalSize - total else { throw ResourcePreparationError.limitExceeded }
                    total += resource.count
                    let destination = resourceDirectory.appendingPathComponent(request.filename)
                    #if os(iOS) || os(tvOS)
                    try resource.write(to: destination, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
                    #else
                    try resource.write(to: destination, options: .atomic)
                    #endif
                    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destination.path)
                    resources.append(SnapshotResource(filename: request.filename, content: resource))
                    downloaded[request.filename] = request
                }
            }
            if phase == 0 {
                try Task.checkCancellation()
                let late = try Self.decodePlan(await Self.callCore(content, workspace: workspace.path, planInputs: true))
                guard late.resources.allSatisfy({ $0.kind == "geodata" }) else { throw ResourcePreparationError.invalidResource }
                requests = late.resources
            }
        }
        try Task.checkCancellation()
        let compiled = try await Self.callCore(content, workspace: workspace.path)
        try Task.checkCancellation()
        return PreparedConfiguration(yaml: compiled, resources: resources)
    }

    // 限制并发，同时按清单顺序落盘，避免完成顺序影响快照。
    private func fetchBatch(_ batch: ArraySlice<CoreResourcePlan.Request>, localResources: [String: Data]) async throws -> [Data] {
        try await withThrowingTaskGroup(of: (Int, Data).self) { group in
            for (index, request) in batch.enumerated() {
                group.addTask { [fetcher] in
                    try Task.checkCancellation()
                    if request.type == "file" {
                        guard let file = localResources[request.source] else { throw ResourcePreparationError.missingAttachment }
                        return (index, file)
                    }
                    guard let url = URL(string: request.source) else { throw ResourcePreparationError.invalidResource }
                    let bytes = try await fetcher.fetchResource(url, headers: request.headers, maximumSize: request.maximumSize)
                    return (index, bytes)
                }
            }
            var ordered = Array(repeating: Data(), count: batch.count)
            for try await (index, bytes) in group { ordered[index] = bytes }
            return ordered
        }
    }

    private static func decodePlan(_ data: Data) throws -> CoreResourcePlan {
        let plan = try JSONDecoder().decode(CoreResourcePlan.self, from: data)
        guard plan.schemaVersion == 1, plan.resources.count <= SnapshotResources.maximumCount,
              Set(plan.resources.map(\.filename)).count == plan.resources.count else { throw ResourcePreparationError.invalidResource }
        for request in plan.resources {
            guard SnapshotResources.accepts(request.filename), ["proxy", "rule", "geodata"].contains(request.kind),
                  ["http", "file"].contains(request.type), !request.source.isEmpty, request.source.utf8.count <= 16384,
                  request.maximumSize > 0,
                  request.maximumSize <= (request.kind == "proxy" ? SnapshotReader.maximumSize : SnapshotResources.maximumFileSize) else {
                throw ResourcePreparationError.invalidResource
            }
            if request.kind == "geodata" {
                guard ["geoip", "geosite", "mmdb", "asn"].contains(request.name),
                      request.filename == SnapshotReader.digest(Data(("geodata\0" + request.name).utf8)) + ".dat" else {
                    throw ResourcePreparationError.invalidResource
                }
            }
        }
        return plan
    }

    private static func callCore(_ content: Data, workspace: String?, planInputs: Bool = false) async throws -> Data {
        let result: (Int32, Data, ConfigurationIssue?) = await Task.detached {
            var output = Data(repeating: 0, count: workspace == nil || planInputs ? 1024 * 1024 : SnapshotReader.maximumSize)
            let capacity = Int32(output.count)
            let status = output.withUnsafeMutableBytes { destination in
                content.withUnsafeBytes { input in
                    let source = input.baseAddress!.assumingMemoryBound(to: CChar.self)
                    let target = destination.baseAddress!.assumingMemoryBound(to: CChar.self)
                    if let workspace {
                        return workspace.withCString {
                            if planInputs { return VelunePlanResourcesWithInputs(source, Int32(input.count), $0, target, capacity) }
                            return VeluneCompileResources(source, Int32(input.count), $0, target, capacity)
                        }
                    }
                    return VelunePlanResources(source, Int32(input.count), target, capacity)
                }
            }
            return (status, status > 0 ? Data(output.prefix(Int(status))) : Data(), status == -1 ? Self.explainFailure(content) : nil)
        }.value
        switch result.0 {
        case 1...: return result.1
        case -3: throw CoreProfileValidationError.busy
        case -7: throw ResourcePreparationError.limitExceeded
        case -8: throw ResourcePreparationError.unsupported
        case -9: throw ResourcePreparationError.invalidResource
        case -10: throw ResourcePreparationError.geodataRequired
        default:
            if let issue = result.2 { throw issue }
            throw CoreProfileValidationError.invalidConfiguration
        }
    }

    private static func explainFailure(_ content: Data) -> ConfigurationIssue? {
        var output = Data(repeating: 0, count: 16 * 1024)
        let capacity = Int32(output.count)
        let length = output.withUnsafeMutableBytes { destination in
            content.withUnsafeBytes { source in
                VeluneExplainConfigurationFailure(source.baseAddress!.assumingMemoryBound(to: CChar.self),
                    Int32(source.count), destination.baseAddress!.assumingMemoryBound(to: CChar.self), capacity)
            }
        }
        guard length > 0, length <= capacity else { return nil }
        return try? ConfigurationIssue.decode(Data(output.prefix(Int(length))), source: content)
    }

}
