import Foundation
import Observation

@MainActor @Observable final class VeluneAppModel {
    let tunnel: TunnelController
    let controlDriver: any CoreControlling
    let logHistory = LogHistoryCache()
    let nodes: NodeController
    let connections: ConnectionController
    let nodeCollection = NodeCollectionController()
    let offlineCatalog = OfflineCatalogController()
    let preselection = PreselectionController()
    let sync = SyncSettingsController()
    private(set) var backupService: BackupService?
    private(set) var nodeURIConverter: (any NodeURIConverting)?
    private(set) var localQueueService: LocalSyncQueueService?
    var preparationNotice: String?
    var importNotice: String?
    var importMissingAttachment = false
    var runningLibraryState = RunningProfileLibraryState.unchanged
    var conflictRecoveries: [ConflictRecoverySummary] = []
    @ObservationIgnored private var libraryPresentationReady = false
    @ObservationIgnored private var cachedRunningIdentity: TunnelIdentity?
    @ObservationIgnored private var cachedRunningSourceRevision: UUID?

    private(set) var isSyntheticNodeSession = false
    #if DEBUG && targetEnvironment(simulator)
    @ObservationIgnored private var nodeTestDriver: NodeUITestDriver?
    @ObservationIgnored var feedbackSession: SyntheticLibraryFeedback?
    @ObservationIgnored var feedbackRoot: URL?
    @ObservationIgnored var feedbackRunningReference: SnapshotConfiguration?
    #endif

    init() {
        let driver = SystemTunnelDriver()
        tunnel = TunnelController(driver: driver)
        #if DEBUG && targetEnvironment(simulator)
        if ProcessInfo.processInfo.environment["VELUNE_UI_TEST_NODES"] == "1",
           let rootID = UUID(uuidString: ProcessInfo.processInfo.environment["VELUNE_UI_TEST_ROOT"] ?? "") {
            let testDriver = NodeUITestDriver(rootID: rootID)
            nodeTestDriver = testDriver
            controlDriver = testDriver
            nodes = NodeController(driver: testDriver)
            connections = ConnectionController(driver: testDriver)
        } else { controlDriver = driver; nodes = NodeController(driver: driver); connections = ConnectionController(driver: driver) }
        #else
        controlDriver = driver
        nodes = NodeController(driver: driver)
        connections = ConnectionController(driver: driver)
        #endif
    }

    #if DEBUG && targetEnvironment(simulator)
    private var resourceMemberTestProvider: ResourceMemberUITestProvider?
    #endif
    var resourceProvider: (any ProfileResourceProviding)? {
        #if DEBUG && targetEnvironment(simulator)
        if let resourceMemberTestProvider { return resourceMemberTestProvider }
        #endif
        return preparationService
    }
    func resourcesUpdated(_ profileID: UUID) async {
        if offlineCatalog.profileID == profileID { await offlineCatalog.bind(profileID) }
    }

    func profileRevisionChanged(_ profileID: UUID) async {
        do { try await reload(); await sync.refresh(); await resourcesUpdated(profileID) }
        catch { errorMessage = AppErrorText.message(error) }
    }

    var profiles: [ProfileRecord] = []
    var selectedID: UUID?
    var isBusy = false
    var errorMessage: String?
    var importPresented = false

    @ObservationIgnored var library: ProfileLibrary?
    @ObservationIgnored private var preparationService: PreparedConfigurationService?
    @ObservationIgnored private var sharedContainer: URL?
    @ObservationIgnored private var routingContainer: URL?
    @ObservationIgnored private var loaded = false

    var diagnosticState: DiagnosticHostState {
        #if DEBUG && targetEnvironment(simulator)
        let synthetic = ProcessInfo.processInfo.environment["VELUNE_UI_TEST_LOG_FIXTURE"] == "1" || ProcessInfo.processInfo.environment["VELUNE_UI_TEST_LOG_FAILURE"] == "1"
        let mode: DiagnosticMode = isSyntheticNodeSession ? (synthetic ? .synthetic : .localCore) : .system
        #else
        let mode = DiagnosticMode.system
        #endif
        return DiagnosticHostState(phase: tunnel.phase, systemStatus: tunnel.systemStatus, failure: tunnel.failure, mode: mode)
    }

    var ruleSimulationNotice: String? { isSyntheticNodeSession ? "本地核心规则测试，不建立系统隧道。" : nil }

    var connectionSimulationNotice: String? {
        #if DEBUG && targetEnvironment(simulator)
        guard isSyntheticNodeSession else { return nil }
        return ProcessInfo.processInfo.environment["VELUNE_UI_TEST_CONNECTIONS"] == "1"
            ? "合成连接测试，不访问 iCloud 或建立系统隧道。" : "本地内核测试，不建立系统隧道。"
        #else
        return nil
        #endif
    }

    var canPreselect: Bool { !tunnel.canDisconnect && nodes.session == nil }
    var nodeProfileID: UUID? { nodes.session?.identity?.profileID ?? tunnel.activeIdentity?.profileID ?? selectedID }
    var nodeProfileRevisionID: UUID? { profiles.first { $0.id == nodeProfileID }?.revisionID }

    var selected: ProfileRecord? { profiles.first { $0.id == selectedID } }
    var running: ProfileRecord? { profiles.first { $0.id == tunnel.activeIdentity?.profileID } }

    func load() async {
        guard !loaded else { return }
        loaded = true
        var queueRoot: URL?
        #if DEBUG && targetEnvironment(simulator)
        var resourceFixture: ResourceUITestFetcher?
        let revisionFixture = ProfileRevisionUITestSupport.enabled ? ProfileRevisionUITestFetcher() : nil
        #endif
        do {
            var support = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                     appropriateFor: nil, create: true).appendingPathComponent("Velune")
            #if DEBUG && targetEnvironment(simulator)
            if let value = ProcessInfo.processInfo.environment["VELUNE_UI_TEST_ROOT"], let id = UUID(uuidString: value) {
                support = support.appendingPathComponent("UITests").appendingPathComponent(id.uuidString)
            }
            #endif
            #if DEBUG && targetEnvironment(simulator)
            feedbackRoot = support
            #endif
            var resourceFetcher: any ResourceFetching = SubscriptionDownloader()
            #if DEBUG && targetEnvironment(simulator)
            resourceFixture = ResourceUITestSupport.enabled ? ResourceUITestFetcher() : nil
            if let resourceFixture { resourceFetcher = resourceFixture }
            #endif
            var subscriptionFetcher: any SubscriptionFetching = SubscriptionDownloader()
            #if DEBUG && targetEnvironment(simulator)
            if let revisionFixture { subscriptionFetcher = revisionFixture }
            if QRCodeImportUITestSupport.enabled { subscriptionFetcher = QRCodeImportUITestFetcher() }
            #endif
            let validator = try CoreProfileValidator(directory: support.appendingPathComponent("validation"), fetcher: resourceFetcher)
            nodeURIConverter = try CoreNodeURIConverter(directory: support.appendingPathComponent("node-uri-conversion"))
            library = try ProfileLibrary(
                root: support.appendingPathComponent("library"), secrets: KeychainProfileSecrets(),
                fetcher: subscriptionFetcher, validator: validator
            )
            if let library { nodeCollection.attach(library) }
            if let library {
                let service = try PreparedConfigurationService(library: library, directory: support.appendingPathComponent("preparation"), fetcher: resourceFetcher)
                preparationService = service
                offlineCatalog.attach(service)
                do { try await service.cleanup() } catch { preparationNotice = "部分准备缓存尚待清理，原始配置不受影响。" }
            }
            #if !targetEnvironment(simulator)
            sharedContainer = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: TunnelIdentifiers.appGroup)
            #endif
            #if targetEnvironment(simulator)
            routingContainer = support.appendingPathComponent("simulator-routing")
            #else
            routingContainer = sharedContainer
            #endif
            if let service = preparationService, let routingContainer {
                preselection.attach(OfflinePreselectionService(preparations: service, container: routingContainer))
            }
            if try await library?.retryRemovalCleanup() == false { errorMessage = "部分已删除配置的本地数据仍待清理，请稍后重试。" }
            if let library {
                let setup = try HostSyncFactory.make(library: library, root: support)
                queueRoot = setup.outboxRoot
                sync.attach(setup.manager, synthetic: setup.synthetic) { [weak self] in
                    guard let self else { return }
                    do { try await self.reload() } catch { self.errorMessage = AppErrorText.message(error) }
                }
                await sync.resume()
            }
            try await reload()
        } catch { errorMessage = AppErrorText.message(error) }
        await tunnel.refresh()
        #if DEBUG && targetEnvironment(simulator)
        let offlineFixture = ProcessInfo.processInfo.environment["VELUNE_UI_TEST_OFFLINE"] == "1"
            && UUID(uuidString: ProcessInfo.processInfo.environment["VELUNE_UI_TEST_ROOT"] ?? "") != nil
        if (nodeTestDriver != nil || offlineFixture), let library {
            do {
                let records = try await library.records()
                let profileID: UUID
                if let existing = records.first(where: { $0.name == "Node UI fixture" }) { profileID = existing.id }
                else {
                    profileID = try await library.importLocal(name: "Node UI fixture", content: NodeUITestDriver.configuration).id
                    try await reload()
                }
                if offlineFixture {
                    try await library.select(profileID)
                    try await reload()
                    isSyntheticNodeSession = true
                }
                if let nodeTestDriver {
                    if ProcessInfo.processInfo.environment["VELUNE_UI_TEST_APPLY_PRESELECTION"] == "1",
                       let prepared = try await preparationService?.cachedProfile(profileID) {
                        try await nodeTestDriver.start(profileID: profileID, configuration: prepared.snapshot.yaml,
                            storeContainer: routingContainer,
                            preparation: RoutingPreparationIdentity(sourceRevisionID: prepared.sourceRevisionID, yaml: prepared.snapshot.yaml))
                    } else {
                        try await nodeTestDriver.start(profileID: profileID, storeContainer: routingContainer)
                    }
                    isSyntheticNodeSession = true
                    nodes.bind(nodeTestDriver.report)
                }
            } catch { errorMessage = "合成节点测试未能启动。" }
        }
        #endif
        #if DEBUG && targetEnvironment(simulator)
        if SyntheticQueueSetup.enabled, let library, let queueRoot {
            do { try await SyntheticQueueSetup.prepare(library: library, root: queueRoot); try await reload() }
            catch { errorMessage = "本机同步记录测试未能准备。" }
        }
        #endif
        #if DEBUG && targetEnvironment(simulator)
        if let resourceFixture, let library, let preparationService {
            do {
                try await ResourceUITestSupport.prepare(library: library, service: preparationService, fetcher: resourceFixture)
                if ResourceUITestSupport.membersEnabled { resourceMemberTestProvider = ResourceMemberUITestProvider(service: preparationService) }
                try await reload()
            } catch { errorMessage = "合成资源准备测试未能启动。" }
        }
        #endif
        #if DEBUG && targetEnvironment(simulator)
        if LocalResourceUITestSupport.enabled, let library, let preparationService {
            do { try await LocalResourceUITestSupport.prepare(library: library, service: preparationService); try await reload() }
            catch { errorMessage = "本地附件合成测试未能准备。" }
        }
        #endif
        #if DEBUG && targetEnvironment(simulator)
        if let revisionFixture, let library {
            do { try await ProfileRevisionUITestSupport.prepare(library: library, fetcher: revisionFixture); try await reload() }
            catch { errorMessage = "配置编辑合成测试未能准备。" }
        }
        #endif
        if let library {
            backupService = BackupService(library: library)
            if let queueRoot { localQueueService = LocalSyncQueueService(library: library, root: queueRoot) }
        }
    }

    @discardableResult
    func perform(_ action: @MainActor (ProfileLibrary) async throws -> Void) async -> Bool {
        guard !isBusy, let library else { return false }
        isBusy = true
        errorMessage = nil
        defer { isBusy = false }
        do {
            try await action(library)
            try await reload()
            await sync.refresh()
            return true
        } catch is CancellationError {
            return false
        } catch {
            errorMessage = AppErrorText.message(error)
            return false
        }
    }

    func performImport(deferred: Bool, action: @MainActor (ProfileLibrary) async throws -> ProfileRecord) async -> Bool {
        importMissingAttachment = false
        return await ImportPreparation.$current.withValue(ImportPreparation()) {
            await perform { library in
                let profile: ProfileRecord
                do { profile = try await action(library) }
                catch ResourcePreparationError.missingAttachment {
                    importMissingAttachment = true
                    throw ResourcePreparationError.missingAttachment
                }
                if try await library.selectedProfileID() == nil { try await library.select(profile.id) }
                if deferred {
                    preparationNotice = "已保存原文。请在配置资源中补齐本地附件后再连接。"
                } else if let preparationService {
                    do {
                        let outcome = try await preparationService.prepareProfile(profile.id)
                        preparationNotice = PreparedConfiguration.compatibilityNotice(outcome.profile.snapshot.yaml)
                        if let preparationNotice { importNotice = "已导入「\(profile.name)」。" + preparationNotice }
                    } catch {
                        preparationNotice = "配置已保存，资源缓存未完成。连接时将重试。"
                        importNotice = preparationNotice
                    }
                }
            }
        }
    }

    func syncAccountChanged() async {
        guard !sync.isSynthetic, sync.state.phase == .enabled || sync.state.phase == .waitingForKey else { return }
        await sync.inspect()
    }

    func select(_ id: UUID) async { _ = await perform { try await $0.select(id) } }

    func remove(_ ids: [UUID]) async {
        _ = await perform { library in
            for id in ids {
                if try await library.remove(id) == false { self.errorMessage = "配置已删除，部分本地数据将在稍后重试清理。" }
                do { try await self.preparationService?.remove(id) }
                catch { self.preparationNotice = "配置已删除，部分准备缓存将在稍后重试清理。" }
            }
        }
    }

    func connect() async {
        let attempt = ConnectionSnapshotAttempt()
        do {
            try await tunnel.connect { [self] in
                guard let library, let preparationService, let id = selectedID, let record = selected else { throw AppSetupError.noProfile }
                guard let sharedContainer else { throw AppSetupError.sharedContainerMissing }
                let outcome = try await preparationService.prepareProfile(id, force: false)
                let prepared = outcome.profile.snapshot
                let fallback = outcome.usingPreviousAfterFailure ? "资源刷新未完成，本次使用最近校验的准备结果。" : nil
                let notices = [fallback, PreparedConfiguration.compatibilityNotice(prepared.yaml)].compactMap { $0 }
                preparationNotice = notices.isEmpty ? nil : notices.joined()
                guard try await library.records().first(where: { $0.id == id })?.revisionID == record.revisionID else {
                    throw ProfileLibraryError.revisionConflict
                }
                try Task.checkCancellation()
                let snapshot = RuntimeSnapshot(profileID: id, yaml: prepared.yaml, resources: prepared.resources,
                                               sourceRevisionID: outcome.profile.sourceRevisionID)
                let store = SnapshotStore(container: sharedContainer)
                try await store.saveCandidate(snapshot)
                try Task.checkCancellation()
                try await store.activate(snapshot.revisionID)
                attempt.revisionID = snapshot.revisionID
                return TunnelIdentity(profileID: id, revisionID: snapshot.revisionID)
            }
        } catch is CancellationError {
            await restorePreviousSnapshot(attempt.revisionID)
        } catch {
            errorMessage = AppErrorText.message(error)
            await restorePreviousSnapshot(attempt.revisionID)
        }
    }

    private func restorePreviousSnapshot(_ revision: UUID?) async {
        guard let revision, let sharedContainer, !tunnel.systemStatus.isActive,
              FileManager.default.fileExists(atPath: sharedContainer.appendingPathComponent("previous-snapshot.json").path)
        else { return }
        do { _ = try await SnapshotStore(container: sharedContainer).rollback(ifActiveRevisionID: revision) }
        catch { errorMessage = "连接未完成，上一份运行配置的恢复也未完成，请重新选择配置后重试。" }
    }

    func recoveryPreview(_ id: UUID) async throws -> ConflictRecoveryPreview {
        guard let library else { throw ProfileLibraryError.fileUnavailable }
        return try await library.conflictRecoveryPreview(id)
    }
    func retainRecovery(_ token: ConflictRecoveryToken, name: String) async -> Bool {
        await perform { _ = try await $0.retainConflictRecovery(token, name: name) }
    }
    func refreshRunningLibraryState() async {
        guard libraryPresentationReady else { runningLibraryState = .unchanged; return }
        guard let identity = tunnel.activeIdentity else {
            cachedRunningIdentity = nil; cachedRunningSourceRevision = nil
            runningLibraryState = .unchanged
            #if DEBUG && targetEnvironment(simulator)
            if let reference = feedbackRunningReference {
                runningLibraryState = .evaluate(profileID: reference.profileID, sourceRevisionID: reference.sourceRevisionID, profiles: profiles)
            }
            #endif
            return
        }
        if cachedRunningIdentity != identity, let sharedContainer {
            let reference = try? await Task.detached { try SnapshotReader.activeConfiguration(in: sharedContainer) }.value
            guard tunnel.activeIdentity == identity else { return }
            if let reference, reference.profileID == identity.profileID, reference.revisionID == identity.revisionID {
                cachedRunningIdentity = identity; cachedRunningSourceRevision = reference.sourceRevisionID
            } else { cachedRunningIdentity = nil; cachedRunningSourceRevision = nil }
        }
        runningLibraryState = .evaluate(profileID: identity.profileID, sourceRevisionID: cachedRunningSourceRevision, profiles: profiles)
    }
    func backupDidRestore() async {
        do { try await reload() }
        catch { errorMessage = AppErrorText.message(error) }
    }
    private func reload() async throws {
        do {
            guard let library else { libraryPresentationReady = false; runningLibraryState = .unchanged; return }
            let latestProfiles = try await library.records()
            let selected = try await library.selectedProfileID()
            let recoveries = try await library.conflictRecoveries()
            profiles = latestProfiles; selectedID = selected; conflictRecoveries = recoveries
            libraryPresentationReady = true
        } catch {
            libraryPresentationReady = false; runningLibraryState = .unchanged
            throw error
        }
        await nodeCollection.refresh()
        await refreshRunningLibraryState()
    }
}

@MainActor private final class ConnectionSnapshotAttempt { var revisionID: UUID? }

private enum AppSetupError: Error, Equatable { case noProfile, sharedContainerMissing }

enum AppErrorText {
    static func message(_ error: any Error) -> String {
        if let issue = error as? ConfigurationIssue { return issue.errorDescription ?? "配置未通过检查。" }
        if let error = error as? CoreProfileValidationError { return error.errorDescription ?? "配置未通过检查。" }
        if let error = error as? ResourcePreparationError { return error.errorDescription ?? "资源准备失败。" }
        if let error = error as? SubscriptionDownloadError {
            switch error {
            case .secureTransportRequired: return "系统要求安全连接，请使用 HTTPS 订阅地址。"
            case .httpStatus(let code): return "服务返回错误（\(code)），请稍后更新。"
            case .oversized: return "下载内容超过容量限制。"
            case .invalidURL: return "请检查订阅地址与请求设置。"
            default: return "下载失败，请检查网络或稍后重试。"
            }
        }
        if let error = error as? ProfileLibraryError {
            switch error {
            case .invalidName: return "请输入不超过 120 字的配置名称。"
            case .revisionConflict: return "配置在操作期间已变化，请重新打开后重试。"
            case .remoteReadOnly: return "请先复制为本地配置，再进行编辑。"
            case .deferredValidationUnavailable: return "当前校验器不支持稍后准备资源，请使用默认导入检查。"
            case .credentialsUnavailable: return "无法访问本机钥匙串，请检查系统解锁与签名状态。"
            case .notFound: return "这份配置已被删除。"
            default: return "无法保存配置，请检查文件或稍后重试。"
            }
        }
        if let error = error as? TunnelControlError {
            switch error {
            case .unsupportedEnvironment: return "模拟器可验证配置管理，系统隧道需要在真实设备上验证。"
            case .extensionApprovalRequired: return "请在系统设置中允许 Velune 网络扩展；若系统提示重启，请先完成重启。"
            case .providerMismatch: return "运行中的配置与本次请求不一致，请断开后重试。"
            case .busy: return "连接操作仍在进行，请稍候。"
            default: return "连接未完成，请检查系统 VPN 授权与网络后重试。"
            }
        }
        if let error = error as? AppSetupError {
            return error == .noProfile ? "请先导入并选择一份配置。" : "共享容器不可用，请检查 App Group 签名能力。"
        }
        return "操作未完成，请稍后重试。"
    }
}
