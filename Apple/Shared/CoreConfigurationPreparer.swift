import Foundation

struct PreparedConfiguration: Sendable {
    let yaml: Data
    let resources: [SnapshotResource]
    let target: RuntimeTarget
    let adaptationReport: AdaptationReport?
    let rawHTTPPayloads: [String: Data]

    init(
        yaml: Data,
        resources: [SnapshotResource],
        target: RuntimeTarget = .appleTunnel,
        adaptationReport: AdaptationReport? = nil,
        rawHTTPPayloads: [String: Data] = [:]
    ) {
        self.yaml = yaml
        self.resources = resources
        self.target = target
        self.adaptationReport = adaptationReport
        self.rawHTTPPayloads = rawHTTPPayloads
    }

    static func compatibilityNotice(_ yaml: Data, report: AdaptationReport? = nil) -> String? {
        if let notice = report?.compatibilityNotice { return notice }
        let prefix = "# velune-skipped-url-regex: "
        guard yaml.starts(with: prefix.utf8),
              let count = Int(String(decoding: yaml.prefix(64).dropFirst(prefix.utf8.count).prefix { $0 != 10 }, as: UTF8.self)),
              count > 0 else { return nil }
        return "已跳过 \(count) 条不支持的 URL-REGEX 规则。相关请求将匹配后续规则，原文已保留。"
    }
}

/// 准备阶段实时进度，供导入页与配置详情页展示。
enum PreparationProgress: Sendable, Equatable {
    case planning
    case downloading(completed: Int, total: Int)
    case compiling
    case validating
    case publishing

    var title: String {
        switch self {
        case .planning: return "正在分析配置与依赖"
        case .downloading(let done, let total): return "正在获取规则和数据库（\(done)/\(total)）"
        case .compiling: return "正在生成目标运行配置"
        case .validating: return "正在用目标内核校验"
        case .publishing: return "正在保存运行版本"
        }
    }
}

private struct CoreResourcePlan: Decodable {
    struct Request: Decodable, Equatable, Hashable {
        let filename: String
        let kind: String
        let name: String
        let type: String
        let source: String
        let headers: [String: [String]]
        let maximumSize: Int

        func hash(into hasher: inout Hasher) {
            hasher.combine(type)
            hasher.combine(source)
            for key in headers.keys.sorted() {
                hasher.combine(key)
                hasher.combine(headers[key] ?? [])
            }
        }
    }
    let schemaVersion: Int
    let resources: [Request]
}

private struct FetchCacheKey: Hashable {
    let type: String
    let source: String
    let canonicalHeaders: String

    init(_ request: CoreResourcePlan.Request) {
        type = request.type
        source = request.source
        canonicalHeaders = request.headers.keys.sorted().map { key in
            key.lowercased() + "=" + (request.headers[key] ?? []).joined(separator: ",")
        }.joined(separator: "&")
    }

    // 仅以单向哈希命名本地缓存文件，绝不落盘原始 URL、查询令牌或请求头。
    var diskCacheFilename: String {
        SnapshotReader.digest(Data("velune-http-provider-v1\0\(type)\0\(source)\0\(canonicalHeaders)".utf8)) + ".bin"
    }
}

/// 描述次级资源下载失败的脱敏信息（仅含资源类别、名称与主机名，绝不包含路径或查询令牌）。
struct ResourceDownloadError: Error, Equatable, Sendable, DeferredResourceFailure {
    let kind: String
    let name: String
    let host: String?
    let underlying: SubscriptionDownloadError

    var deferredResourceSummary: String {
        let kindLabel: String
        switch kind {
        case "proxy": kindLabel = "节点资源"
        case "rule": kindLabel = "规则资源"
        case "geodata": kindLabel = "Geo 数据库"
        default: kindLabel = "外部资源"
        }
        let hostText = host.map { "（\($0)）" } ?? ""
        return "\(kindLabel)「\(name)」\(hostText)暂未完成下载。"
    }
}

/// 为常见公共 GitHub Raw / MetaCubeX Geo 默认地址生成官方 jsDelivr 镜像回退列表。
/// 携带自定义请求头时绝不启用镜像，防止向第三方 CDN 转发敏感认证头。
enum ResourceFallbackURLs {
    static func candidates(
        kind: String,
        name: String,
        sourceURL: String,
        headers: [String: [String]],
        preferLocalGeoMirrors: Bool = false
    ) -> [URL] {
        let trimmed = sourceURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let original = URL(string: trimmed) else { return [] }
        guard headers.isEmpty else { return [original] }

        var urls: [URL] = []
        var seen = Set<String>()
        func append(_ raw: String) {
            guard let url = URL(string: raw), seen.insert(url.absoluteString).inserted else { return }
            urls.append(url)
        }

        if kind == "geodata" {
            let mirrors = GeoBaselineStore.publicMirrorURLs(for: name, preferredFilename: original.lastPathComponent)
            if preferLocalGeoMirrors {
                // 默认优先使用国内高可达 CDN 镜像，避免无缓存时先卡在境外或自建自定义 geox-url 上。
                for mirror in mirrors { append(mirror.absoluteString) }
                append(original.absoluteString)
            } else {
                append(original.absoluteString)
                for mirror in mirrors { append(mirror.absoluteString) }
            }
            return urls
        }

        append(original.absoluteString)
        if let githubMirrorPath = githubRawMirrorPath(for: original) {
            for mirrorHost in ["testingcf.jsdelivr.net", "fastly.jsdelivr.net", "gcore.jsdelivr.net", "cdn.jsdelivr.net"] {
                append("https://\(mirrorHost)/gh/\(githubMirrorPath)")
            }
            append("https://gh-proxy.com/\(original.absoluteString)")
            append("https://ghfast.top/\(original.absoluteString)")
            return urls
        }
        if let host = original.host?.lowercased(),
           ["cdn.jsdelivr.net", "fastly.jsdelivr.net", "gcore.jsdelivr.net", "testingcf.jsdelivr.net"].contains(host) {
            let tail = original.path + (original.query.map { "?\($0)" } ?? "")
            for mirrorHost in ["testingcf.jsdelivr.net", "fastly.jsdelivr.net", "gcore.jsdelivr.net", "cdn.jsdelivr.net"] where mirrorHost != host {
                append("https://\(mirrorHost)\(tail)")
            }
            return urls
        }
        if let releaseMirrors = githubReleaseMirrorURLs(for: original) {
            for mirror in releaseMirrors {
                append(mirror)
            }
            append("https://gh-proxy.com/\(original.absoluteString)")
            append("https://ghfast.top/\(original.absoluteString)")
        }
        return urls
    }

    private static func githubReleaseMirrorURLs(for url: URL) -> [String]? {
        guard url.scheme?.lowercased() == "https",
              url.host?.lowercased() == "github.com",
              url.query == nil,
              url.user == nil,
              url.password == nil else { return nil }
        let parts = url.path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard parts.count >= 6, parts[2] == "releases", parts[3] == "download" else { return nil }
        let owner = parts[0], repo = parts[1], file = parts.dropFirst(5).joined(separator: "/")
        guard owner.lowercased() == "metacubex", repo.lowercased() == "meta-rules-dat", !file.isEmpty else { return nil }
        return ["testingcf.jsdelivr.net", "fastly.jsdelivr.net", "gcore.jsdelivr.net", "cdn.jsdelivr.net"].map {
            "https://\($0)/gh/MetaCubeX/meta-rules-dat@release/\(file)"
        }
    }

    private static func githubRawMirrorPath(for url: URL) -> String? {
        guard url.scheme?.lowercased() == "https",
              let host = url.host?.lowercased(),
              url.query == nil,
              url.user == nil,
              url.password == nil else { return nil }
        let parts = url.path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        if host == "raw.githubusercontent.com" {
            // 形态：/<owner>/<repo>/<ref>/<path...> 或 /<owner>/<repo>/refs/heads/<branch>/<path...>
            guard parts.count >= 4 else { return nil }
            let owner = parts[0], repo = parts[1]
            let branch: String
            let fileParts: ArraySlice<String>
            if parts.count >= 6, parts[2] == "refs", parts[3] == "heads" {
                branch = parts[4]
                fileParts = parts.dropFirst(5)
            } else {
                branch = parts[2]
                fileParts = parts.dropFirst(3)
            }
            guard !branch.isEmpty, !fileParts.isEmpty else { return nil }
            return "\(owner)/\(repo)@\(branch)/\(fileParts.joined(separator: "/"))"
        }
        if host == "github.com", parts.count >= 5, parts[2] == "raw" {
            // 形态：/<owner>/<repo>/raw/<ref>/<path...> 或 /<owner>/<repo>/raw/refs/heads/<branch>/<path...>
            let owner = parts[0], repo = parts[1]
            let branch: String
            let fileParts: ArraySlice<String>
            if parts.count >= 7, parts[3] == "refs", parts[4] == "heads" {
                branch = parts[5]
                fileParts = parts.dropFirst(6)
            } else {
                branch = parts[3]
                fileParts = parts.dropFirst(4)
            }
            guard !branch.isEmpty, !fileParts.isEmpty else { return nil }
            return "\(owner)/\(repo)@\(branch)/\(fileParts.joined(separator: "/"))"
        }
        return nil
    }
}

/// 脱敏后的 CoreBridge 资源诊断摘要（绝不包含订阅 URL、本机路径或凭据）。
struct CoreResourceDiagnostic: Decodable, Sendable, Equatable {
    let schemaVersion: Int
    let stage: String
    let kind: String
    let name: String
    let reason: String
    let actual: Int
    let limit: Int

    var localizedMessage: String {
        let kindLabel: String
        switch kind {
        case "proxy": kindLabel = "节点资源"
        case "rule": kindLabel = "规则资源"
        case "geodata": kindLabel = "Geo 数据库"
        default: kindLabel = "配置"
        }
        let target = name.isEmpty ? kindLabel : "\(kindLabel)「\(name)」"
        let byteReasons: Set<String> = [
            "compiledYAMLSizeExceeded", "totalResourceSizeExceeded",
            "expandedRuleSizeExceeded", "mrsDecodedSizeExceeded", "mrsExpandedSizeExceeded"
        ]
        if byteReasons.contains(reason), actual > 0, limit > 0 {
            let actualText = Int64(actual).formatted(.byteCount(style: .binary))
            let limitText = Int64(limit).formatted(.byteCount(style: .binary))
            return "\(target)超出容量上限（当前 \(actualText)，上限 \(limitText)）。"
        }
        if reason == "providerCountExceeded" || reason == "resourceCountExceeded", limit > 0 {
            return "\(target)数量超出上限（当前 \(actual) 项，上限 \(limit) 项）。"
        }
        if reason == "mrsRuleCountExceeded", limit > 0 {
            return "\(target)规则条数超出上限（当前 \(actual) 条，上限 \(limit) 条）。"
        }
        if reason == "yamlNodeBudgetExceeded" {
            return "\(target)展开后的结构节点过多（超出解析预算 \(limit)）。"
        }
        if reason == "geoDigestMismatch" || reason == "ruleDigestMismatch" {
            return "\(target)文件校验不一致，请重新准备资源。"
        }
        if reason == "geoBinaryInvalid" || reason == "invalidMRS" || reason == "invalidMRSHeader" || reason == "invalidMRSZstd" || reason == "invalidResourcePayload" {
            return "\(target)格式或内容无法通过检查。"
        }
        if !name.isEmpty {
            return "\(target)准备失败（\(reason)）。"
        }
        return "配置与资源超过当前容量限制（\(reason)）。"
    }
}

enum ResourcePreparationError: Error, LocalizedError {
    case unsupported, geodataRequired, missingAttachment, invalidResource, limitExceeded
    case detailedLimitExceeded(String)
    case detailedInvalidResource(String)

    var errorDescription: String? {
        switch self {
        case .unsupported: return "此资源格式或下载路由尚未支持。可使用 YAML 节点资源，以及 YAML/text 或 domain/ipcidr MRS 规则资源。"
        case .geodataRequired: return "这份配置需要 Geo 数据库，数据库资源准备尚未完成。"
        case .missingAttachment: return "配置引用了本地资源，请同时导入对应的资源文件。"
        case .invalidResource: return "资源无法通过检查，已保留原来的配置。"
        case .limitExceeded: return "配置与资源超过当前容量限制，请减少资源后重试。"
        case .detailedLimitExceeded(let detail): return detail
        case .detailedInvalidResource(let detail): return detail
        }
    }
}

// 每次准备使用独立工作目录；跨 await 重入时不会覆盖另一份候选资源。
actor CoreConfigurationPreparer {
    private let directory: URL
    private let fetcher: any ResourceFetching
    private let executor: any CoreOperationExecuting
    private let geoBaseline: any GeoBaselineProviding

    init(
        directory: URL,
        fetcher: any ResourceFetching = SubscriptionDownloader(),
        executor: any CoreOperationExecuting = InProcessCoreExecutor(),
        geoBaseline: any GeoBaselineProviding = GeoBaselineStore()
    ) throws {
        self.directory = directory
        self.fetcher = fetcher
        self.executor = executor
        self.geoBaseline = geoBaseline
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }

    func localResourceRequirements(_ content: Data) async throws -> [LocalResourceRequirement] {
        guard !content.isEmpty, content.count <= SnapshotReader.maximumSize else { throw CoreProfileValidationError.invalidConfiguration }
        try Task.checkCancellation()
        let data = try await executor.planResources(content: content)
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
        let data = try await executor.planResources(content: content)
        let plan = try JSONDecoder().decode(CoreResourcePlan.self, from: data)
        guard plan.schemaVersion == 1, plan.resources.count <= SnapshotResources.maximumCount,
              Set(plan.resources.map(\.filename)).count == plan.resources.count else { throw ResourcePreparationError.invalidResource }
        if !plan.resources.isEmpty { return .needsResources }
        _ = try await prepare(content)
        return .ready
    }

    func buildNodeCatalog(_ yaml: Data, resources: [SnapshotResource]) async throws -> Data {
        let workspace = directory.appendingPathComponent("catalog-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: workspace) }
        return try await executor.buildNodeCatalog(yaml: yaml, resources: resources, workspace: workspace)
    }

    private static let maximumHTTPCacheBytes = 96 * 1024 * 1024

    private var httpCacheDirectory: URL {
        directory.appendingPathComponent("http-cache", isDirectory: true)
    }

    /// 将同一导入/更新周期内已下载的原始 HTTP provider 资源写入本地磁盘缓存，避免跨 target 切换时重复联网拉取。
    func seedCachedHTTPPayloads(_ payloads: [String: Data]) {
        guard !payloads.isEmpty else { return }
        for (filename, data) in payloads where !data.isEmpty && data.count <= SnapshotResources.maximumFileSize {
            storeCachedHTTPResource(filename: filename, data: data)
        }
        trimHTTPCacheIfNeeded()
    }

    func prepare(
        _ content: Data,
        localResources: [String: Data] = [:],
        target: RuntimeTarget = .appleTunnel,
        coreSettings: CoreSettings = CoreSettingsStore.load(),
        preferCachedHTTPResources: Bool = false,
        progress: (@Sendable (PreparationProgress) -> Void)? = nil
    ) async throws -> PreparedConfiguration {
        do {
            return try await prepareAttempt(
                content,
                localResources: localResources,
                target: target,
                coreSettings: coreSettings,
                preferCachedHTTPResources: preferCachedHTTPResources,
                progress: progress
            )
        } catch let error as UsedDiskHTTPCacheCompilationFailure {
            // 若复用磁盘缓存后编译校验失败，自动清理相关缓存键并回退联网拉取一次进行自愈。
            removeCachedHTTPResources(filenames: error.cachedFilenames)
            return try await prepareAttempt(
                content,
                localResources: localResources,
                target: target,
                coreSettings: coreSettings,
                preferCachedHTTPResources: false,
                progress: progress
            )
        }
    }

    private struct UsedDiskHTTPCacheCompilationFailure: Error {
        let cachedFilenames: Set<String>
    }

    private func prepareAttempt(
        _ content: Data,
        localResources: [String: Data],
        target: RuntimeTarget,
        coreSettings: CoreSettings,
        preferCachedHTTPResources: Bool,
        progress: (@Sendable (PreparationProgress) -> Void)?
    ) async throws -> PreparedConfiguration {
        guard !content.isEmpty, content.count <= SnapshotReader.maximumSize else { throw CoreProfileValidationError.invalidConfiguration }
        try Task.checkCancellation()
        progress?(.planning)
        var requests = try Self.decodePlan(await executor.planResources(content: content)).resources
        let workspace = directory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: workspace) }
        let resourceDirectory = workspace.appendingPathComponent("resources", isDirectory: true)
        try FileManager.default.createDirectory(at: resourceDirectory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])

        var resources: [SnapshotResource] = []
        var downloaded: [String: CoreResourcePlan.Request] = [:]
        var fetchedPayloadCache: [FetchCacheKey: Data] = [:]
        var rawHTTPPayloads: [String: Data] = [:]
        var usedDiskCachedFilenames = Set<String>()
        var wroteNewHTTPCache = false
        var total = 0
        let preferLocalGeo = !UserDefaults.standard.bool(forKey: "velune.geo.preferSubscriptionURL")
        let canUpgradeGeoIPToMMDB: Bool
        if target == .appleTunnel && preferLocalGeo,
           let mmdb = await geoBaseline.fallbackAsset(for: "mmdb"),
           !mmdb.isEmpty, mmdb.count <= SnapshotResources.maximumFileSize {
            canUpgradeGeoIPToMMDB = true
        } else {
            canUpgradeGeoIPToMMDB = false
        }

        for phase in 0..<2 {
            if canUpgradeGeoIPToMMDB {
                requests = Self.rewritingGeoIPToMMDBIfNeeded(requests)
            }
            let pending = try requests.filter { request in
                if let previous = downloaded[request.filename] {
                    guard previous == request else { throw ResourcePreparationError.invalidResource }
                    return false
                }
                if request.type == "file", localResources[request.source] == nil { throw ResourcePreparationError.missingAttachment }
                return true
            }
            guard resources.count + pending.count <= SnapshotResources.maximumCount else { throw ResourcePreparationError.limitExceeded }
            if !pending.isEmpty {
                // 按来源与请求头去重，避免多条规则引用同一远端文件时重复拉取。
                var uniqueKeys: [FetchCacheKey] = []
                var seenKeys = Set<FetchCacheKey>()
                var representative: [FetchCacheKey: CoreResourcePlan.Request] = [:]
                for req in pending where req.type == "http" {
                    let key = FetchCacheKey(req)
                    if fetchedPayloadCache[key] == nil,
                       preferCachedHTTPResources,
                       req.kind != "geodata",
                       let cached = loadCachedHTTPResource(filename: key.diskCacheFilename, maximumSize: req.maximumSize) {
                        fetchedPayloadCache[key] = cached
                        rawHTTPPayloads[key.diskCacheFilename] = cached
                        usedDiskCachedFilenames.insert(key.diskCacheFilename)
                    }
                    if fetchedPayloadCache[key] == nil, seenKeys.insert(key).inserted {
                        uniqueKeys.append(key)
                        representative[key] = req
                    }
                }
                let totalToFetch = pending.count
                let preCachedCount = pending.filter { $0.type == "http" && fetchedPayloadCache[FetchCacheKey($0)] != nil }.count
                progress?(.downloading(completed: min(totalToFetch, preCachedCount), total: totalToFetch))

                // 滑动窗口并发（最多 4 并发），一个完成立即补充下一个，不被慢资源阻塞整批。
                if !uniqueKeys.isEmpty {
                    let fetched = try await fetchWithWindow(keys: uniqueKeys, representative: representative, concurrency: 4) { done in
                        progress?(.downloading(completed: min(totalToFetch, preCachedCount + done), total: totalToFetch))
                    }
                    for (key, data) in fetched {
                        fetchedPayloadCache[key] = data
                        if representative[key]?.kind != "geodata" {
                            rawHTTPPayloads[key.diskCacheFilename] = data
                            storeCachedHTTPResource(filename: key.diskCacheFilename, data: data)
                            wroteNewHTTPCache = true
                        }
                    }
                }

                for request in pending {
                    try Task.checkCancellation()
                    let resource: Data
                    if request.type == "file" {
                        guard let file = localResources[request.source] else { throw ResourcePreparationError.missingAttachment }
                        resource = file
                    } else {
                        guard let bytes = fetchedPayloadCache[FetchCacheKey(request)] else { throw ResourcePreparationError.invalidResource }
                        resource = bytes
                    }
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
                progress?(.downloading(completed: totalToFetch, total: totalToFetch))
            }
            if phase == 0 {
                try Task.checkCancellation()
                let late: CoreResourcePlan
                do {
                    late = try Self.decodePlan(await executor.planResourcesWithInputs(content: content, workspace: workspace))
                } catch where !usedDiskCachedFilenames.isEmpty && !(error is CancellationError) {
                    throw UsedDiskHTTPCacheCompilationFailure(cachedFilenames: usedDiskCachedFilenames)
                }
                guard late.resources.allSatisfy({ $0.kind == "geodata" }) else { throw ResourcePreparationError.invalidResource }
                requests = late.resources
            }
        }
        if wroteNewHTTPCache {
            trimHTTPCacheIfNeeded()
        }
        try Task.checkCancellation()
        progress?(.compiling)
        let compiled: (yaml: Data, report: AdaptationReport?)
        do {
            compiled = try await executor.compileResources(
                content: content,
                workspace: workspace,
                target: target,
                optionsJSON: coreSettings.compilerOptionsJSON
            )
        } catch where !usedDiskCachedFilenames.isEmpty && !(error is CancellationError) {
            throw UsedDiskHTTPCacheCompilationFailure(cachedFilenames: usedDiskCachedFilenames)
        }
        try Task.checkCancellation()
        // 编译期可能将大型 YAML/Text 规则集原地预编译为紧凑 .mrs 文件，重新同步落盘字节以保证清单哈希一致。
        var syncedResources: [SnapshotResource] = []
        syncedResources.reserveCapacity(resources.count)
        var syncedTotal = 0
        for item in resources {
            let diskURL = resourceDirectory.appendingPathComponent(item.filename)
            let updatedData = (try? Data(contentsOf: diskURL)) ?? item.content
            let itemMax = downloaded[item.filename]?.maximumSize ?? SnapshotResources.maximumFileSize
            guard !updatedData.isEmpty,
                  updatedData.count <= itemMax,
                  updatedData.count <= SnapshotResources.maximumTotalSize - syncedTotal else {
                throw ResourcePreparationError.limitExceeded
            }
            syncedTotal += updatedData.count
            syncedResources.append(SnapshotResource(filename: item.filename, content: updatedData))
        }
        resources = syncedResources
        total = syncedTotal
        progress?(.validating)
        let enrichedReport = compiled.report ?? AdaptationReport(
            target: target,
            sourceBytes: content.count,
            compiledBytes: compiled.yaml.count,
            resourceCount: resources.count,
            resourceTotalBytes: total
        )
        return PreparedConfiguration(
            yaml: compiled.yaml,
            resources: resources,
            target: target,
            adaptationReport: enrichedReport,
            rawHTTPPayloads: rawHTTPPayloads
        )
    }

    private func loadCachedHTTPResource(filename: String, maximumSize: Int) -> Data? {
        let fileURL = httpCacheDirectory.appendingPathComponent(filename)
        guard let values = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
              values.isRegularFile == true,
              values.isSymbolicLink != true,
              let size = values.fileSize,
              size > 0,
              size <= maximumSize,
              let data = try? Data(contentsOf: fileURL),
              !data.isEmpty,
              data.count <= maximumSize else {
            return nil
        }
        return data
    }

    private func storeCachedHTTPResource(filename: String, data: Data) {
        let fm = FileManager.default
        let cacheDir = httpCacheDirectory
        do {
            if !fm.fileExists(atPath: cacheDir.path) {
                try fm.createDirectory(at: cacheDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                var excluded = cacheDir
                var values = URLResourceValues()
                values.isExcludedFromBackup = true
                try? excluded.setResourceValues(values)
            }
            let destination = cacheDir.appendingPathComponent(filename)
            #if os(iOS) || os(tvOS)
            try data.write(to: destination, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            #else
            try data.write(to: destination, options: .atomic)
            #endif
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destination.path)
        } catch {
            // 磁盘缓存写入失败不影响主编译流程。
        }
    }

    private func removeCachedHTTPResources(filenames: Set<String>) {
        let fm = FileManager.default
        for filename in filenames {
            try? fm.removeItem(at: httpCacheDirectory.appendingPathComponent(filename))
        }
    }

    private func trimHTTPCacheIfNeeded() {
        let fm = FileManager.default
        let cacheDir = httpCacheDirectory
        guard let urls = try? fm.contentsOfDirectory(
            at: cacheDir,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return }

        var entries: [(url: URL, size: Int, modifiedAt: Date)] = []
        var totalBytes = 0
        for url in urls where url.pathExtension == "bin" {
            guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]),
                  values.isRegularFile == true,
                  let size = values.fileSize else { continue }
            totalBytes += size
            entries.append((url, size, values.contentModificationDate ?? .distantPast))
        }
        guard totalBytes > Self.maximumHTTPCacheBytes else { return }
        entries.sort { $0.modifiedAt < $1.modifiedAt }
        for entry in entries where totalBytes > Self.maximumHTTPCacheBytes {
            if (try? fm.removeItem(at: entry.url)) != nil {
                totalBytes -= entry.size
            }
        }
    }

    private func fetchWithWindow(
        keys: [FetchCacheKey],
        representative: [FetchCacheKey: CoreResourcePlan.Request],
        concurrency: Int,
        onComplete: @Sendable (Int) -> Void
    ) async throws -> [FetchCacheKey: Data] {
        var results: [FetchCacheKey: Data] = [:]
        try await withThrowingTaskGroup(of: (FetchCacheKey, Data).self) { group in
            var nextIndex = 0
            func submitNext() {
                guard nextIndex < keys.count else { return }
                let key = keys[nextIndex]
                nextIndex += 1
                guard let request = representative[key] else { return }
                group.addTask { [fetcher, geoBaseline] in
                    try Task.checkCancellation()
                    let preferLocalGeo = !UserDefaults.standard.bool(forKey: "velune.geo.preferSubscriptionURL")
                    // 默认优先 0ms 复用本地缓存或应用内置 Geo 基线；仅当用户主动关闭该开关时才尊重订阅自定义 geox-url。
                    if request.kind == "geodata",
                       let baseline = await geoBaseline.preferredAsset(for: request.name, sourceURL: request.source, preferLocalOverCustom: preferLocalGeo),
                       !baseline.isEmpty, baseline.count <= request.maximumSize {
                        return (key, baseline)
                    }
                    guard let url = URL(string: request.source) else { throw ResourcePreparationError.invalidResource }
                    let candidates = ResourceFallbackURLs.candidates(
                        kind: request.kind,
                        name: request.name,
                        sourceURL: request.source,
                        headers: request.headers,
                        preferLocalGeoMirrors: preferLocalGeo
                    )
                    let bytes = try await Self.fetchWithFallback(
                        fetcher: fetcher,
                        geoBaseline: geoBaseline,
                        request: request,
                        originalHost: url.host,
                        candidates: candidates.isEmpty ? [url] : candidates
                    )
                    if request.kind == "geodata" {
                        await geoBaseline.storeFallback(name: request.name, data: bytes)
                    }
                    return (key, bytes)
                }
            }
            for _ in 0..<min(max(1, concurrency), keys.count) { submitNext() }
            var completed = 0
            while let (key, bytes) = try await group.next() {
                results[key] = bytes
                completed += 1
                onComplete(completed)
                submitNext()
            }
        }
        return results
    }

    private static func fetchWithFallback(
        fetcher: any ResourceFetching,
        geoBaseline: any GeoBaselineProviding,
        request: CoreResourcePlan.Request,
        originalHost: String?,
        candidates: [URL]
    ) async throws -> Data {
        let isGeodata = request.kind == "geodata"
        let hasMirrors = candidates.count > 1
        var lastError: SubscriptionDownloadError = .transport
        var checkedLocalFallback = false

        for (index, candidate) in candidates.enumerated() {
            try Task.checkCancellation()
            let isOriginal = index == 0
            // 主地址存在回退候选时采用短超时快速探测，避免未开启代理时卡死等待。
            let reqTimeout: TimeInterval
            let resTimeout: TimeInterval
            let allowRetry: Bool
            if isGeodata && isOriginal && hasMirrors {
                reqTimeout = 10
                resTimeout = 30
                allowRetry = false
            } else if isGeodata {
                reqTimeout = 20
                resTimeout = 120
                allowRetry = false
            } else if isOriginal && hasMirrors {
                reqTimeout = 15
                resTimeout = 60
                allowRetry = false
            } else {
                reqTimeout = 45
                resTimeout = 180
                allowRetry = !hasMirrors
            }

            // 仅向原始地址携带自定义请求头，绝不向公共镜像泄露敏感认证头。
            let candidateHeaders = isOriginal ? request.headers : [:]
            do {
                let bytes = try await fetchResourceAttempt(
                    fetcher: fetcher,
                    url: candidate,
                    headers: candidateHeaders,
                    maximumSize: request.maximumSize,
                    requestTimeout: reqTimeout,
                    resourceTimeout: resTimeout,
                    allowRetry: allowRetry
                )
                // 预检拦截被污染的镜像响应或 HTML 错误页，避免毒化本地缓存并继续尝试下一候选。
                let rejectedByPrecheck = isGeodata
                    ? !GeoBaselineStore.isPlausibleAsset(name: request.name, data: bytes)
                    : Self.looksLikeHTMLErrorPage(bytes)
                if rejectedByPrecheck {
                    lastError = .transport
                    if isGeodata && isOriginal && !checkedLocalFallback {
                        checkedLocalFallback = true
                        if let local = await geoBaseline.fallbackAsset(for: request.name),
                           !local.isEmpty, local.count <= request.maximumSize {
                            return local
                        }
                    }
                    if index + 1 < candidates.count {
                        continue
                    }
                    throw ResourceDownloadError(
                        kind: request.kind,
                        name: request.name,
                        host: originalHost,
                        underlying: .transport
                    )
                }
                return bytes
            } catch let error as SubscriptionDownloadError {
                lastError = error
                let canFallback = Self.shouldFallback(after: error, isGeodata: isGeodata)
                // 自定义 geox-url 失败后先 0ms 检查本地已缓存/手动导入的基线，再继续尝试公共镜像。
                if isGeodata && isOriginal && canFallback && !checkedLocalFallback {
                    checkedLocalFallback = true
                    if let local = await geoBaseline.fallbackAsset(for: request.name),
                       !local.isEmpty, local.count <= request.maximumSize {
                        return local
                    }
                }
                if index + 1 < candidates.count && canFallback {
                    continue
                }
                throw ResourceDownloadError(
                    kind: request.kind,
                    name: request.name,
                    host: originalHost,
                    underlying: error
                )
            }
        }
        throw ResourceDownloadError(
            kind: request.kind,
            name: request.name,
            host: originalHost,
            underlying: lastError
        )
    }

    private static func looksLikeHTMLErrorPage(_ data: Data) -> Bool {
        let head = data.prefix(256).drop(while: { $0 == 0x20 || $0 == 0x09 || $0 == 0x0D || $0 == 0x0A })
        guard !head.isEmpty else { return false }
        let prefix = String(decoding: head.prefix(32), as: UTF8.self).lowercased()
        return prefix.hasPrefix("<!doctype html") || prefix.hasPrefix("<html")
    }

    private static func shouldFallback(after error: SubscriptionDownloadError, isGeodata: Bool) -> Bool {
        if error.isTransportFailure { return true }
        if case .httpStatus(let code) = error {
            if isGeodata && (code == 403 || code == 404) { return true }
            return code == 429 || (500...599).contains(code)
        }
        return false
    }

    private static func fetchResourceAttempt(
        fetcher: any ResourceFetching,
        url: URL,
        headers: [String: [String]],
        maximumSize: Int,
        requestTimeout: TimeInterval,
        resourceTimeout: TimeInterval,
        allowRetry: Bool
    ) async throws -> Data {
        do {
            return try await fetcher.fetchResource(
                url,
                headers: headers,
                maximumSize: maximumSize,
                requestTimeout: requestTimeout,
                resourceTimeout: resourceTimeout
            )
        } catch let error as SubscriptionDownloadError where allowRetry && error.isTransportFailure {
            try Task.checkCancellation()
            try await Task.sleep(for: .milliseconds(300))
            try Task.checkCancellation()
            return try await fetcher.fetchResource(
                url,
                headers: headers,
                maximumSize: maximumSize,
                requestTimeout: requestTimeout,
                resourceTimeout: resourceTimeout
            )
        }
    }

    private static func rewritingGeoIPToMMDBIfNeeded(_ requests: [CoreResourcePlan.Request]) -> [CoreResourcePlan.Request] {
        let mmdbFilename = SnapshotReader.digest(Data("geodata\0mmdb".utf8)) + ".dat"
        let defaultMMDBSource = "https://testingcf.jsdelivr.net/gh/MetaCubeX/meta-rules-dat@release/geoip.metadb"
        var result: [CoreResourcePlan.Request] = []
        var seenFilenames = Set<String>()
        for request in requests {
            let mapped: CoreResourcePlan.Request
            if request.kind == "geodata", request.name == "geoip", request.type == "http" {
                mapped = CoreResourcePlan.Request(
                    filename: mmdbFilename,
                    kind: "geodata",
                    name: "mmdb",
                    type: "http",
                    source: defaultMMDBSource,
                    headers: [:],
                    maximumSize: SnapshotResources.maximumFileSize
                )
            } else {
                mapped = request
            }
            if seenFilenames.insert(mapped.filename).inserted {
                result.append(mapped)
            }
        }
        return result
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
}
