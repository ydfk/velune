import Foundation
import Testing
@testable import VeluneConfiguration

@Suite(.timeLimit(.minutes(1)))
struct RuntimeVersionAndCacheTests {
    @Test func deterministicSnapshotIDDependsOnTargetAndSource() {
        let profileID = UUID()
        let sourceRev = UUID()
        let yaml = Data("mode: rule\nrules:\n  - MATCH,DIRECT\n".utf8)
        let id1 = RuntimeVersionKey.snapshotID(
            profileID: profileID, sourceRevisionID: sourceRev, sourceDigest: String(repeating: "a", count: 64),
            localAttachmentRevisionID: nil, target: .appleTunnel,
            compiledYAMLDigest: SnapshotReader.digest(yaml), resourceManifestDigest: RuntimeVersionKey.resourceManifestDigest(for: [] as [SnapshotResource])
        )
        let id2 = RuntimeVersionKey.snapshotID(
            profileID: profileID, sourceRevisionID: sourceRev, sourceDigest: String(repeating: "a", count: 64),
            localAttachmentRevisionID: nil, target: .appleTunnel,
            compiledYAMLDigest: SnapshotReader.digest(yaml), resourceManifestDigest: RuntimeVersionKey.resourceManifestDigest(for: [] as [SnapshotResource])
        )
        let idProxy = RuntimeVersionKey.snapshotID(
            profileID: profileID, sourceRevisionID: sourceRev, sourceDigest: String(repeating: "a", count: 64),
            localAttachmentRevisionID: nil, target: .macLocalProxy,
            compiledYAMLDigest: SnapshotReader.digest(yaml), resourceManifestDigest: RuntimeVersionKey.resourceManifestDigest(for: [] as [SnapshotResource])
        )
        #expect(id1 == id2)
        #expect(id1 != idProxy)
    }

    @Test func loadRuntimeBuildReturnsStaleCachesWithoutBlockingAndIsolatesCorruptCatalog() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = PreparedProfileCache(root: root)
        let profileID = UUID()
        let sourceRev = UUID()
        let source = Data("mode: rule\nrules: ['MATCH,DIRECT']\n".utf8)
        let yaml = Data("mode: rule\nrules:\n  - MATCH,DIRECT\n".utf8)
        let catalog = OfflineNodeCatalog(mode: "rule", groups: [
            CatalogGroup(name: "GLOBAL", type: "Selector", defaultSelection: "DIRECT", selectable: true, members: [
                CatalogMember(name: "DIRECT", type: "Direct")
            ])
        ])
        let report = AdaptationReport(target: .macLocalProxy, dnsStrategy: "local-proxy-system-resolver",
                                      sourceBytes: source.count, compiledBytes: yaml.count)
        let baseDate = Date(timeIntervalSince1970: 1_700_000_000)
        _ = try await cache.save(
            profileID: profileID, sourceRevisionID: sourceRev, source: source, yaml: yaml,
            resources: [], catalog: catalog, catalogAvailability: .available,
            preparedAt: baseDate, target: .macLocalProxy, adaptationReport: report
        )

        // 59 分钟：新鲜命中
        let fresh = await cache.loadRuntimeBuild(
            profileID: profileID, sourceRevisionID: sourceRev, source: source, target: .macLocalProxy,
            now: baseDate.addingTimeInterval(59 * 60)
        )
        if case .hit(let build) = fresh {
            #expect(!build.isStale)
            #expect(build.report?.dnsStrategy == "local-proxy-system-resolver")
        } else {
            Issue.record("预期新鲜命中缓存")
        }

        // 61 分钟与 24 小时：仍返回可连接构建，仅标记 isStale = true，不阻挡连接
        for minutes in [61.0, 24.0 * 60.0] {
            let stale = await cache.loadRuntimeBuild(
                profileID: profileID, sourceRevisionID: sourceRev, source: source, target: .macLocalProxy,
                now: baseDate.addingTimeInterval(minutes * 60)
            )
            if case .hit(let build) = stale {
                #expect(build.isStale)
                #expect(build.catalogAvailability == .available)
            } else {
                Issue.record("预期过期缓存仍返回 hit")
            }
        }

        // 目标隔离：查询 appleTunnel 不得误用 macLocalProxy 缓存
        let otherTarget = await cache.loadRuntimeBuild(
            profileID: profileID, sourceRevisionID: sourceRev, source: source, target: .appleTunnel,
            now: baseDate
        )
        if case .missing = otherTarget {} else { Issue.record("不同 target 应隔离返回 missing") }

        // 损坏 catalog.json 不阻挡运行版本加载，且标记 catalogAvailability 为 unavailable
        let objectsDir = root.appendingPathComponent("objects")
        let entryDir = try FileManager.default.contentsOfDirectory(at: objectsDir, includingPropertiesForKeys: nil)[0]
        try Data("corrupted".utf8).write(to: entryDir.appendingPathComponent("catalog.json"))
        let resilient = await cache.loadRuntimeBuild(
            profileID: profileID, sourceRevisionID: sourceRev, source: source, target: .macLocalProxy, now: baseDate
        )
        if case .hit(let build) = resilient {
            #expect(build.catalogAvailability == .unavailable)
        } else {
            Issue.record("损坏 catalog.json 不应阻挡 loadRuntimeBuild")
        }

        // 再生离线目录后恢复 available
        try await cache.updateCatalog(profileID: profileID, sourceRevisionID: sourceRev, source: source,
                                      target: .macLocalProxy, catalog: catalog)
        let repaired = await cache.loadRuntimeBuild(
            profileID: profileID, sourceRevisionID: sourceRev, source: source, target: .macLocalProxy, now: baseDate
        )
        if case .hit(let build) = repaired {
            #expect(build.catalogAvailability == .available)
        } else {
            Issue.record("再生目录后应恢复 available")
        }
    }

    @Test func loadRuntimeBuildRejectsOutdatedAdapterVersion() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = PreparedProfileCache(root: root)
        let profileID = UUID()
        let sourceRev = UUID()
        let source = Data("mode: rule\nrules: ['MATCH,DIRECT']\n".utf8)
        let yaml = Data("mode: rule\nrules:\n  - MATCH,DIRECT\n".utf8)
        let baseDate = Date(timeIntervalSince1970: 1_700_000_000)
        let outdatedReport = AdaptationReport(
            target: .appleTunnel,
            adapterVersion: AdaptationReport.currentAdapterVersion - 1,
            dnsStrategy: "tunnel-default-nameserver",
            sourceBytes: source.count,
            compiledBytes: yaml.count
        )
        _ = try await cache.save(
            profileID: profileID, sourceRevisionID: sourceRev, source: source, yaml: yaml,
            resources: [], catalog: nil, catalogAvailability: .unavailable,
            preparedAt: baseDate, target: .appleTunnel, adaptationReport: outdatedReport
        )
        let result = await cache.loadRuntimeBuild(
            profileID: profileID, sourceRevisionID: sourceRev, source: source, target: .appleTunnel,
            now: baseDate
        )
        if case .versionMismatch = result {} else {
            Issue.record("旧 adapterVersion 缓存应返回 versionMismatch")
        }
    }

    @Test func snapshotStoreReusesDeterministicVersionAndPrunesOrphans() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SnapshotStore(container: root)
        let profileID = UUID()
        let sourceRev = UUID()
        let yaml = Data("mode: rule\nrules:\n  - MATCH,DIRECT\n".utf8)
        let rev1 = RuntimeSnapshot(profileID: profileID, revisionID: UUID(), yaml: yaml, sourceRevisionID: sourceRev)
        let rev2 = RuntimeSnapshot(profileID: profileID, revisionID: UUID(), yaml: yaml, sourceRevisionID: sourceRev)
        let rev3 = RuntimeSnapshot(profileID: profileID, revisionID: UUID(), yaml: yaml, sourceRevisionID: sourceRev)

        try await store.saveCandidate(rev1)
        try await store.activate(rev1.revisionID)
        try await store.markConfirmedGood(rev1.revisionID)
        // 相同版本重复写入零拷贝通过
        try await store.saveCandidate(rev1)

        try await store.saveCandidate(rev2)
        try await store.activate(rev2.revisionID)
        try await store.saveCandidate(rev3)
        try await store.activate(rev3.revisionID)

        // rev1 被 last-known-good 保留，rev2 被 previous 保留，rev3 被 active 保留
        let orphan = RuntimeSnapshot(profileID: profileID, revisionID: UUID(), yaml: yaml, sourceRevisionID: sourceRev)
        try await store.saveCandidate(orphan)
        let stagingDir = root.appendingPathComponent("runtime-snapshots/.staging-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: stagingDir, withIntermediateDirectories: true)

        let removed = try await store.prune()
        #expect(removed == 2)
        #expect(try SnapshotReader.configuration(for: rev1.revisionID, in: root).revisionID == rev1.revisionID)
        #expect(try SnapshotReader.lastKnownGoodConfiguration(in: root).revisionID == rev1.revisionID)
    }

    @Test func hotConnectLocalReadAndZeroCopyReuseTwentyIterations() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let container = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: container)
        }
        let cache = PreparedProfileCache(root: root)
        let store = SnapshotStore(container: container)
        let profileID = UUID()
        let sourceRev = UUID()
        let source = Data("mode: rule\nrules:\n  - MATCH,DIRECT\n".utf8)
        let yaml = Data("mode: rule\nrules:\n  - MATCH,DIRECT\n".utf8)
        let geoPayload = Data(repeating: 0x42, count: 64 * 1024)
        let geoName = SnapshotReader.digest(Data("geodata\0geosite".utf8)) + ".dat"
        let baseDate = Date(timeIntervalSince1970: 1_700_000_000)

        _ = try await cache.save(
            profileID: profileID, sourceRevisionID: sourceRev, source: source, yaml: yaml,
            resources: [SnapshotResource(filename: geoName, content: geoPayload)],
            catalog: nil, catalogAvailability: .unavailable,
            preparedAt: baseDate, target: .macLocalProxy,
            adaptationReport: AdaptationReport(target: .macLocalProxy, sourceBytes: source.count, compiledBytes: yaml.count,
                                               resourceCount: 1, resourceTotalBytes: geoPayload.count)
        )

        var elapsedMs: [Double] = []
        for _ in 0..<20 {
            let start = ProcessInfo.processInfo.systemUptime
            let loaded = await cache.loadRuntimeBuild(
                profileID: profileID, sourceRevisionID: sourceRev, source: source,
                target: .macLocalProxy, now: baseDate.addingTimeInterval(120)
            )
            guard case .hit(let build) = loaded else {
                Issue.record("热连接路径未命中缓存")
                return
            }
            try await store.saveCandidateFromLocations(
                profileID: profileID,
                revisionID: build.snapshotRevisionID,
                sourceRevisionID: build.sourceRevisionID,
                yaml: build.yaml,
                resourceLocations: build.geoResourceLocations
            )
            try await store.activate(build.snapshotRevisionID)
            try await store.markConfirmedGood(build.snapshotRevisionID)
            _ = try await store.prune(retaining: [build.snapshotRevisionID])
            elapsedMs.append((ProcessInfo.processInfo.systemUptime - start) * 1000)
        }

        let snapshotsDir = container.appendingPathComponent("runtime-snapshots")
        let dirs = try FileManager.default.contentsOfDirectory(at: snapshotsDir, includingPropertiesForKeys: nil)
        #expect(dirs.count == 1)
        let sorted = elapsedMs.sorted()
        let p50 = sorted[sorted.count / 2]
        let p95 = sorted[min(sorted.count - 1, Int(Double(sorted.count) * 0.95))]
        let maxVal = sorted.last ?? 0
        print(String(format: "HOT_CONNECT_BENCHMARK n=20 p50=%.2fms p95=%.2fms max=%.2fms dirs=%d", p50, p95, maxVal, dirs.count))
    }

    private static func syntheticMMDBPayload() -> Data {
        var bytes = Data(repeating: 0x00, count: 260)
        bytes.append(contentsOf: [0xAB, 0xCD, 0xEF])
        bytes.append(contentsOf: "MaxMind.com".utf8)
        bytes.append(contentsOf: Data(repeating: 0x11, count: 32))
        return bytes
    }

    private static func syntheticGeoProtoPayload() -> Data {
        var bytes = Data([0x0A])
        bytes.append(contentsOf: Data(repeating: 0x22, count: 280))
        return bytes
    }

    @Test func geoBaselineStoreCachesOnlyDefaultPublicSources() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = GeoBaselineStore(cacheDirectory: root)
        let defaultURL = "https://testingcf.jsdelivr.net/gh/MetaCubeX/meta-rules-dat@release/geoip.metadb"
        let customURL = "https://example.invalid/custom/country.mmdb"
        let payload = Self.syntheticMMDBPayload()

        await store.store(name: "mmdb", sourceURL: customURL, data: payload)
        #expect(await store.asset(for: "mmdb", sourceURL: customURL) == nil)
        #expect(await store.asset(for: "mmdb", sourceURL: defaultURL) == nil)

        await store.store(name: "mmdb", sourceURL: defaultURL, data: payload)
        #expect(await store.asset(for: "mmdb", sourceURL: defaultURL) == payload)
        #expect(await store.asset(for: "mmdb", sourceURL: "https://fastly.jsdelivr.net/gh/MetaCubeX/meta-rules-dat@release/geoip.metadb") == payload)
        #expect(await store.asset(for: "mmdb", sourceURL: customURL) == nil)
    }

    @Test func geoBaselineFallbackMirrorsLocalImportAndCleanup() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let localSource = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".dat")
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: localSource)
        }
        let store = GeoBaselineStore(cacheDirectory: root)
        let geoipMirrors = GeoBaselineStore.publicMirrorURLs(for: "geoip")
        #expect(geoipMirrors.first?.host == "testingcf.jsdelivr.net")
        #expect(geoipMirrors.contains { $0.host == "fastly.jsdelivr.net" })
        #expect(geoipMirrors.contains { $0.host == "gcore.jsdelivr.net" })
        #expect(geoipMirrors.contains { $0.host == "raw.gitmirror.com" })
        #expect(geoipMirrors.last?.host == "raw.gitmirror.com")

        let mmdbCountryFirst = GeoBaselineStore.publicMirrorURLs(for: "mmdb", preferredFilename: "country.mmdb")
        #expect(mmdbCountryFirst.first?.lastPathComponent == "country.mmdb")

        let payload = Self.syntheticGeoProtoPayload()
        await store.storeFallback(name: "geoip", data: payload)
        #expect(await store.fallbackAsset(for: "geoip") == payload)

        try payload.write(to: localSource)
        try store.importLocalFile(localSource, for: "geosite")
        let statuses = store.statusList()
        #expect(statuses.first(where: { $0.name == "geoip" })?.byteCount == payload.count)
        #expect(statuses.first(where: { $0.name == "geosite" })?.isCached == true)

        try store.removeAllCached()
        #expect(await store.fallbackAsset(for: "geoip") == nil)
        #expect(store.statusList().allSatisfy { !$0.isCached })
    }

    @Test func geoBaselineStoreRejectsHTMLAndHealsCorruptedCache() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let store = GeoBaselineStore(cacheDirectory: root)
        let htmlErrorPage = Data(("<!DOCTYPE html><html><body>" + String(repeating: "error ", count: 60) + "</body></html>").utf8)
        #expect(!GeoBaselineStore.isPlausibleAsset(name: "geoip", data: htmlErrorPage))
        #expect(!GeoBaselineStore.isPlausibleAsset(name: "mmdb", data: htmlErrorPage))
        #expect(throws: SnapshotError.invalidManifest) {
            try store.store(name: "geoip", data: htmlErrorPage)
        }

        // 模拟磁盘中已有损坏/HTML 的 GeoIP.dat 缓存，读取时必须拒绝并自动清理。
        let fileURL = root.appendingPathComponent("GeoIP.dat")
        let manifestURL = root.appendingPathComponent("GeoIP.dat.sha256")
        try htmlErrorPage.write(to: fileURL)
        try Data(SnapshotReader.digest(htmlErrorPage).utf8).write(to: manifestURL)
        #expect(await store.fallbackAsset(for: "geoip") == nil)
        #expect(!FileManager.default.fileExists(atPath: fileURL.path))
        #expect(!FileManager.default.fileExists(atPath: manifestURL.path))
    }

    @Test func addSubscriptionFallsBackToDeferredWithoutRefetch() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let fetcher = CountingSubscriptionFetcher()
        let validator = DeferredResourceFailingValidator()
        let library = try ProfileLibrary(
            root: root,
            secrets: MemoryProfileSecrets(),
            fetcher: fetcher,
            validator: validator
        )
        let record = try await library.addSubscription(
            name: "测试订阅",
            url: URL(string: "https://example.invalid/sub")!,
            allowUnpreparedResources: false,
            fallbackToDeferredOnResourceError: true
        )
        #expect(await fetcher.count == 1)
        let notice = await library.takeDeferredNotice(for: record.id)
        #expect(notice?.contains("规则资源") == true)
        #expect(await library.takeDeferredNotice(for: record.id) == nil)
    }

    @Test func swiftAndGoCoreBridgeAdapterAndCoreVersionsStayInSync() throws {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let goSourceURL = repoRoot.appendingPathComponent("CoreBridge/resource_compile.go")
        let goSource = try String(contentsOf: goSourceURL, encoding: .utf8)

        let adapterMatch = goSource.range(of: #"CurrentAdapterVer\s*=\s*(\d+)"#, options: .regularExpression)
        #expect(adapterMatch != nil)
        if let adapterMatch {
            let digits = goSource[adapterMatch].filter(\.isNumber)
            #expect(Int(digits) == AdaptationReport.currentAdapterVersion)
        }

        let coreMatch = goSource.range(of: #"CurrentCoreVer\s*=\s*"([^"]+)""#, options: .regularExpression)
        #expect(coreMatch != nil)
        if let coreMatch {
            let parts = goSource[coreMatch].split(separator: "\"")
            #expect(parts.count >= 2)
            if parts.count >= 2 {
                #expect(String(parts[1]) == AdaptationReport.currentCoreVersion)
            }
        }
    }
}

private actor CountingSubscriptionFetcher: SubscriptionFetching {
    private(set) var count = 0
    func fetch(_ url: URL, etag: String?) async throws -> DownloadedSubscription {
        count += 1
        return DownloadedSubscription(content: Data("rules:\n  - MATCH,DIRECT\n".utf8), etag: nil, usage: nil)
    }
}

private struct SyntheticDeferredFailure: DeferredResourceFailure {
    var deferredResourceSummary: String { "规则资源「synthetic-rules」暂未完成下载。" }
}

private struct DeferredResourceFailingValidator: ProfileValidating, BackupProfileValidating {
    func validate(_ content: Data) async throws {
        throw SyntheticDeferredFailure()
    }
    func validateForBackupRestore(_ content: Data) async throws -> BackupValidationResult {
        .needsResources
    }
}

private final class MemoryProfileSecrets: ProfileSecretStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [UUID: URL] = [:]
    func saveSource(_ url: URL, for id: UUID) throws {
        lock.withLock { values[id] = url }
    }
    func source(for id: UUID) throws -> URL {
        try lock.withLock {
            guard let url = values[id] else { throw ProfileLibraryError.credentialsUnavailable }
            return url
        }
    }
    func removeSource(for id: UUID) throws {
        lock.withLock { _ = values.removeValue(forKey: id) }
    }
}
