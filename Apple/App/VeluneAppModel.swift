import Foundation
import Observation
#if os(iOS) && canImport(WidgetKit)
import WidgetKit
#endif

enum AutoSubscriptionCheckReason: Sendable {
    case launch, appActive, connected, periodic
}

@MainActor @Observable final class VeluneAppModel {
    let tunnel: TunnelController
    let controlDriver: any CoreControlling
    let logHistory = LogHistoryCache()
    let nodes: NodeController
    let connections: ConnectionController
    let siteConnectivity = SiteConnectivityController()
    let nodeCollection = NodeCollectionController()
    let offlineCatalog = OfflineCatalogController()
    let preselection = PreselectionController()
    let sync = SyncSettingsController()
    private(set) var backupService: BackupService?
    private(set) var nodeURIConverter: (any NodeURIConverting)?
    private(set) var localQueueService: LocalSyncQueueService?
    private(set) var geoBaselineStore: GeoBaselineStore?
    var preparationNotice: String?
    var preparationProfileID: UUID?
    var preparationProgress: PreparationProgress?
    var selectedReadiness: ProfileReadiness?
    var pendingBackgroundUpdateNotice: String?
    var importNotice: String?
    var importMissingAttachment = false
    var importResourceDownloadFailed = false
    var pendingQuickDeferredURL: URL?
    var pendingQuickDeferredName: String?
    var subscriptionPolicies: [UUID: SubscriptionUpdatePolicy] = [:]
    var appPreferences: AppPreferences = AppPreferencesStore.load()
    var coreSettings: CoreSettings = CoreSettingsStore.load()
    var coreSettingsDirtyForActiveSession = false
    var runningLibraryState = RunningProfileLibraryState.unchanged
    var conflictRecoveries: [ConflictRecoverySummary] = []
    @ObservationIgnored private var libraryPresentationReady = false
    @ObservationIgnored private var cachedRunningIdentity: TunnelIdentity?
    @ObservationIgnored private var cachedRunningSourceRevision: UUID?
    @ObservationIgnored private var pendingStaleRefreshProfileID: UUID?
    @ObservationIgnored private var backgroundRefreshTask: Task<Void, Never>?
    @ObservationIgnored private var activeAttemptSnapshotID: UUID?
    @ObservationIgnored private var scheduleStore: SubscriptionUpdateScheduleStore?
    @ObservationIgnored private var autoUpdateTask: Task<Void, Never>?
    @ObservationIgnored private var autoUpdateScheduledDelay: TimeInterval?
    @ObservationIgnored private var isRunningAutoUpdate = false
    @ObservationIgnored private var pendingAutoUpdateRecheck = false
    @ObservationIgnored private var macPeriodicUpdateTask: Task<Void, Never>?

    private(set) var isSyntheticNodeSession = false
    #if DEBUG && targetEnvironment(simulator)
    @ObservationIgnored private var nodeTestDriver: NodeUITestDriver?
    @ObservationIgnored var feedbackSession: SyntheticLibraryFeedback?
    @ObservationIgnored var feedbackRoot: URL?
    @ObservationIgnored var feedbackRunningReference: SnapshotConfiguration?
    #endif

    #if os(macOS)
    let macDriver = MacProxyDriver()
    let systemIntegration = MacSystemIntegration()
    let trafficMonitor = TrafficMonitor()
    let updater = MacUpdaterService()
    #else
    let iosDriver = SystemTunnelDriver()
    let iosUpdater = IOSReleaseUpdateService()
    #endif

    var activeRuntimeTarget: RuntimeTarget {
        #if os(macOS)
        return (macDriver.tunEnabled || macDriver.shouldPreferTunDaemon) ? .appleTunnel : .macLocalProxy
        #else
        return .appleTunnel
        #endif
    }

    init() {
        #if os(macOS)
        let driver = macDriver
        #else
        let driver = iosDriver
        #endif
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

        tunnel.onSessionConfirmed = { [weak self] identity, _ in
            guard let self else { return }
            await self.handleSessionConfirmed(identity)
        }
        tunnel.onAttemptFinished = { [weak self] identity, succeeded in
            guard let self else { return }
            if !succeeded {
                await self.handleAttemptFailedOrCancelled(identity?.revisionID)
            }
        }
        #if os(macOS)
        macDriver.onNetworkReset = { [weak self] in
            await self?.tunnel.refresh()
        }
        #endif
        syncAppPreferencesToRuntime()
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
        await refreshSelectedReadiness()
    }

    func profileRevisionChanged(_ profileID: UUID) async {
        do {
            try await reload()
            if let preparationService, await ImportPreparation.current?.hasResult == true {
                let result = try await preparationService.buildAndPublish(profileID, target: activeRuntimeTarget, force: false)
                preparationProfileID = profileID
                preparationNotice = PreparedConfiguration.compatibilityNotice(result.profile.snapshot.yaml, report: result.profile.adaptationReport)
            }
            await sync.refresh()
            await resourcesUpdated(profileID)
        } catch { errorMessage = AppErrorText.message(error) }
    }

    var mainSection: MainSection = .overview
    #if os(macOS)
    @ObservationIgnored var mainWindowActive = false
    #endif
    var profiles: [ProfileRecord] = []
    var selectedID: UUID?
    var isBusy = false
    var errorMessage: String?
    var importPresented = false
    var importEntry = ImportEntry.subscription
    var refreshingID: UUID?

    func presentImport(_ entry: ImportEntry = .subscription) {
        importEntry = entry
        importPresented = true
    }

    @ObservationIgnored var library: ProfileLibrary?
    @ObservationIgnored private var preparationService: PreparedConfigurationService?
    @ObservationIgnored private var appSupportDirectory: URL?
    @ObservationIgnored private var sharedContainer: URL?
    @ObservationIgnored private var routingContainer: URL?
    @ObservationIgnored private var loaded = false
    @ObservationIgnored private var loadTask: Task<Void, Never>?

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

    var connectivityPathLabel: String {
        #if os(macOS)
        guard tunnel.canDisconnect else { return "直连（代理未启动）" }
        switch (macDriver.isTunActive, macDriver.isSystemProxyActive) {
        case (true, true): return "TUN + 系统代理"
        case (true, false):
            let dev = macDriver.activeTunDeviceName ?? "utun"
            return "TUN（\(dev)）"
        case (false, true):
            if let port = macDriver.activeMixedPort, port > 0 {
                return "系统代理（:\(port)）"
            }
            return "系统代理"
        case (false, false):
            if let port = macDriver.activeMixedPort, port > 0 {
                return "本地混合端口（127.0.0.1:\(port)）"
            }
            return "直连（无可用监听）"
        }
        #else
        return tunnel.phase == .connected ? "VPN 隧道已连接" : "直连（VPN 未连接）"
        #endif
    }

    var connectivityProxyOverride: SiteProbeProxyOverride? {
        #if os(macOS)
        // 仅当核心运行且未接管 TUN/系统代理时，显式经由本地混合端口发起实测。
        guard tunnel.canDisconnect,
              !macDriver.isTunActive,
              !macDriver.isSystemProxyActive,
              let port = macDriver.activeMixedPort,
              (1...65535).contains(port) else {
            return nil
        }
        return SiteProbeProxyOverride(port: port)
        #else
        return nil
        #endif
    }

    var selected: ProfileRecord? { profiles.first { $0.id == selectedID } }
    var running: ProfileRecord? { profiles.first { $0.id == tunnel.activeIdentity?.profileID } }

    func load() async {
        if let existing = loadTask {
            await existing.value
            return
        }
        if loaded { return }
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.performInitialLoad()
        }
        loadTask = task
        await task.value
        loadTask = nil
    }

    private func performInitialLoad() async {
        guard !loaded else { return }
        defer { loaded = true }
        var queueRoot: URL?
        #if DEBUG && targetEnvironment(simulator)
        var resourceFixture: ResourceUITestFetcher?
        let revisionFixture = ProfileRevisionUITestSupport.enabled ? ProfileRevisionUITestFetcher() : nil
        #endif
        do {
            var support = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                      appropriateFor: nil, create: true).appendingPathComponent("Velune")
            #if os(macOS)
            Self.migrateLegacySandboxSupportIfNeeded(to: support)
            #endif
            appSupportDirectory = support
            #if DEBUG && targetEnvironment(simulator)
            if let value = ProcessInfo.processInfo.environment["VELUNE_UI_TEST_ROOT"], let id = UUID(uuidString: value) {
                support = support.appendingPathComponent("UITests").appendingPathComponent(id.uuidString)
            }
            feedbackRoot = support
            #endif
            var resourceFetcher: any ResourceFetching = makeDownloader()
            #if DEBUG && targetEnvironment(simulator)
            resourceFixture = ResourceUITestSupport.enabled ? ResourceUITestFetcher() : nil
            if let resourceFixture { resourceFetcher = resourceFixture }
            #endif
            var subscriptionFetcher: any SubscriptionFetching = makeDownloader()
            #if DEBUG && targetEnvironment(simulator)
            if let revisionFixture { subscriptionFetcher = revisionFixture }
            if QRCodeImportUITestSupport.enabled { subscriptionFetcher = QRCodeImportUITestFetcher() }
            #endif

            #if os(macOS)
            let coreExecutor: any CoreOperationExecuting = MacCoreWorkerExecutor()
            #else
            let coreExecutor: any CoreOperationExecuting = InProcessCoreExecutor()
            #endif
            let geoBaseline = GeoBaselineStore(
                cacheDirectory: support.appendingPathComponent("geo-baseline", isDirectory: true),
                bundleDirectory: Bundle.main.resourceURL?.appendingPathComponent("GeoBaseline", isDirectory: true)
            )
            geoBaselineStore = geoBaseline
            let validator = try CoreProfileValidator(directory: support.appendingPathComponent("validation"),
                                                     fetcher: resourceFetcher, executor: coreExecutor,
                                                     geoBaseline: geoBaseline)
            nodeURIConverter = try CoreNodeURIConverter(directory: support.appendingPathComponent("node-uri-conversion"),
                                                        executor: coreExecutor)
            let libraryDir = support.appendingPathComponent("library", isDirectory: true)
            #if os(macOS)
            let profileSecrets = KeychainProfileSecrets(fallbackDirectory: libraryDir)
            #else
            let profileSecrets = KeychainProfileSecrets()
            #endif
            library = try ProfileLibrary(
                root: libraryDir, secrets: profileSecrets,
                fetcher: subscriptionFetcher, validator: validator
            )
            scheduleStore = SubscriptionUpdateScheduleStore(root: support.appendingPathComponent("library"))
            if let library {
                nodeCollection.attach(library)
                let service = try PreparedConfigurationService(
                    library: library,
                    directory: support.appendingPathComponent("preparation"),
                    fetcher: resourceFetcher,
                    executor: coreExecutor,
                    geoBaseline: geoBaseline
                )
                preparationService = service
                offlineCatalog.attach(service)
            }
            #if !targetEnvironment(simulator)
            #if os(macOS)
            sharedContainer = TunnelIdentifiers.macRuntimeContainerURL()
            #else
            sharedContainer = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: TunnelIdentifiers.appGroup)
            #endif
            #endif
            #if targetEnvironment(simulator)
            routingContainer = support.appendingPathComponent("simulator-routing")
            #else
            routingContainer = sharedContainer
            #endif
            if let service = preparationService, let routingContainer {
                preselection.attach(OfflinePreselectionService(preparations: service, container: routingContainer))
            }
            if let library {
                let setup = try HostSyncFactory.make(library: library, root: support)
                queueRoot = setup.outboxRoot
                sync.attach(setup.manager, synthetic: setup.synthetic) { [weak self] in
                    guard let self else { return }
                    do { try await self.reload() } catch { self.errorMessage = AppErrorText.message(error) }
                }
            }
            try await reload()
        } catch { errorMessage = AppErrorText.message(error) }

        #if os(iOS)
        await iosDriver.cleanupStaleOnDemandIfNeeded()
        #endif
        await tunnel.refresh()
        publishWidgetSnapshot()
        #if os(macOS)
        await macDriver.inspectStartupState()
        startMacPeriodicAutoUpdateLoop()
        if appPreferences.autoConnectOnLaunch,
           !isSyntheticNodeSession,
           !tunnel.canDisconnect,
           macDriver.pendingRecoveryLease == nil,
           selected != nil,
           canToggleTunnel {
            Task { @MainActor [weak self] in
                await self?.connect()
            }
        }
        #endif
        #if os(iOS)
        iosUpdater.checkIfDue()
        #endif
        scheduleAutoSubscriptionCheck(reason: .launch)

        // 清理、删除重试、快照目录回收与云同步恢复移入低优先级后台任务，不阻塞首屏启动和连接。
        let serviceToClean = preparationService
        let libraryToClean = library
        let containerToPrune = sharedContainer
        let syncController = sync
        Task(priority: .utility) {
            if let serviceToClean { try? await serviceToClean.cleanup() }
            if let libraryToClean { _ = try? await libraryToClean.retryRemovalCleanup() }
            if let containerToPrune { _ = try? await SnapshotStore(container: containerToPrune).prune() }
            await syncController.resume()
        }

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
        if SyntheticQueueSetup.enabled, let library, let queueRoot {
            do { try await SyntheticQueueSetup.prepare(library: library, root: queueRoot); try await reload() }
            catch { errorMessage = "本机同步记录测试未能准备。" }
        }
        if let resourceFixture, let library, let preparationService {
            do {
                try await ResourceUITestSupport.prepare(library: library, service: preparationService, fetcher: resourceFixture)
                if ResourceUITestSupport.membersEnabled { resourceMemberTestProvider = ResourceMemberUITestProvider(service: preparationService) }
                try await reload()
            } catch { errorMessage = "合成资源准备测试未能启动。" }
        }
        if LocalResourceUITestSupport.enabled, let library, let preparationService {
            do { try await LocalResourceUITestSupport.prepare(library: library, service: preparationService); try await reload() }
            catch { errorMessage = "本地附件合成测试未能准备。" }
        }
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

    private func makeDownloader() -> SubscriptionDownloader {
        #if os(macOS)
        return SubscriptionDownloader(localProxyPort: { [weak self] in
            await MainActor.run { [weak self] in
                guard let self, self.tunnel.canDisconnect, let port = self.macDriver.activeMixedPort, (1...65535).contains(port) else {
                    return nil
                }
                return port
            }
        })
        #else
        return SubscriptionDownloader()
        #endif
    }

    func downloadPublicGeoBaselines() async -> String {
        guard let store = geoBaselineStore else { return "本地缓存目录尚未就绪。" }
        let downloader = makeDownloader()
        let targets = ["geoip", "geosite", "mmdb"]
        var succeeded: [String] = []
        var failed: [String] = []
        for name in targets {
            if Task.isCancelled { return "已取消下载。" }
            let mirrors = GeoBaselineStore.publicMirrorURLs(for: name)
            var downloaded: Data?
            for mirror in mirrors {
                if Task.isCancelled { return "已取消下载。" }
                if let bytes = try? await downloader.fetchResource(
                    mirror,
                    headers: [:],
                    maximumSize: SnapshotResources.maximumFileSize,
                    requestTimeout: 15,
                    resourceTimeout: 120
                ), GeoBaselineStore.isPlausibleAsset(name: name, data: bytes) {
                    downloaded = bytes
                    break
                }
            }
            if let downloaded {
                do {
                    try store.store(name: name, data: downloaded)
                    succeeded.append(name)
                } catch {
                    failed.append(name)
                }
            } else {
                failed.append(name)
            }
        }
        if failed.isEmpty {
            return "已更新 \(succeeded.joined(separator: "、"))，后续导入和准备配置将直接复用本地基线。"
        }
        if succeeded.isEmpty {
            return "公共镜像暂不可达，请检查网络或导入本地 Geo 文件。"
        }
        return "已更新 \(succeeded.joined(separator: "、"))；\(failed.joined(separator: "、")) 暂未完成，可稍后重试或导入本地文件。"
    }

    func refreshSelectedReadiness() async {
        guard let id = selectedID, let preparationService else {
            selectedReadiness = nil
            return
        }
        let target = activeRuntimeTarget
        let readiness = await preparationService.inspectReadiness(id, target: target)
        guard selectedID == id, activeRuntimeTarget == target else { return }
        selectedReadiness = readiness
        publishWidgetSnapshot()
    }

    func subscriptionPolicy(for id: UUID) -> SubscriptionUpdatePolicy {
        subscriptionPolicies[id] ?? SubscriptionUpdatePolicy()
    }

    func updateSubscriptionPolicy(_ policy: SubscriptionUpdatePolicy, for id: UUID) async {
        subscriptionPolicies[id] = policy
        if let scheduleStore {
            try? await scheduleStore.setPolicy(policy, for: id)
        }
    }

    func updateCoreSettings(_ next: CoreSettings) async {
        var normalized = next
        normalized.keepAliveIntervalSeconds = next.clampedKeepAliveIntervalSeconds
        normalized.keepAliveIdleSeconds = next.clampedKeepAliveIdleSeconds
        guard normalized != coreSettings else { return }
        coreSettings = normalized
        CoreSettingsStore.save(normalized)
        if tunnel.canDisconnect {
            coreSettingsDirtyForActiveSession = true
        }
        await refreshSelectedReadiness()
    }

    func updateAppPreferences(_ next: AppPreferences) {
        let normalized = AppPreferences(
            appearance: next.appearance,
            delayTestURL: next.delayTestURL,
            delayTestTimeoutMs: next.delayTestTimeoutMs,
            autoConnectOnLaunch: next.autoConnectOnLaunch,
            showMenuBarSpeed: next.showMenuBarSpeed,
            useSystemProxyBypass: next.useSystemProxyBypass,
            systemProxyBypassDomains: next.systemProxyBypassDomains,
            tunStack: next.tunStack,
            tunMTU: next.tunMTU,
            tunStrictRoute: next.tunStrictRoute,
            tunEnableMixedPort: next.tunEnableMixedPort
        )
        guard normalized != appPreferences else { return }
        appPreferences = normalized
        AppPreferencesStore.save(normalized)
        syncAppPreferencesToRuntime()
    }

    func resetAppPreferences() {
        AppPreferencesStore.reset()
        appPreferences = .default
        syncAppPreferencesToRuntime()
    }

    func syncAppPreferencesToRuntime() {
        nodes.delayTestURL = appPreferences.normalizedDelayTestURL
        nodes.delayTestTimeoutMilliseconds = appPreferences.clampedDelayTestTimeoutMs
        #if os(macOS)
        macDriver.useProxyBypass = appPreferences.useSystemProxyBypass
        macDriver.proxyBypassDomains = appPreferences.normalizedBypassDomains
        macDriver.tunOptions = TunStartOptions(
            stack: appPreferences.tunStack.rawValue,
            mtu: appPreferences.clampedTunMTU,
            strictRoute: appPreferences.tunStrictRoute,
            enableMixedPort: appPreferences.tunEnableMixedPort,
            mixedPort: macDriver.configuredPort,
            allowLAN: macDriver.allowLAN,
            tunEnabled: macDriver.tunEnabled
        )
        #endif
    }

    func resetCoreSettings() async {
        CoreSettingsStore.reset()
        coreSettings = .default
        if tunnel.canDisconnect {
            coreSettingsDirtyForActiveSession = true
        }
        await refreshSelectedReadiness()
    }

    func reconnectToApplyCoreSettings() async {
        guard canToggleTunnel else { return }
        if tunnel.canDisconnect {
            await tunnel.disconnect()
        }
        await connect()
    }

    func scheduleAutoSubscriptionCheck(reason: AutoSubscriptionCheckReason) {
        // 初始化尚未完成时忽略抢跑事件，performInitialLoad() 收尾会统一触发 .launch 检查。
        guard library != nil, scheduleStore != nil else { return }
        // 正在下载/检查订阅时绝不取消进行中的任务，仅标记结束后再补一次到期复核。
        if isRunningAutoUpdate {
            pendingAutoUpdateRecheck = true
            return
        }
        let delaySeconds: TimeInterval
        switch reason {
        case .launch: delaySeconds = 2
        case .appActive, .connected: delaySeconds = 2
        case .periodic: delaySeconds = 0
        }
        // 已有更短延迟的待执行检查时保留原任务，避免多个生命周期事件互相取消饿死。
        if autoUpdateTask != nil, let existingDelay = autoUpdateScheduledDelay, existingDelay <= delaySeconds {
            return
        }
        autoUpdateTask?.cancel()
        autoUpdateScheduledDelay = delaySeconds
        autoUpdateTask = Task(priority: .utility) { [weak self] in
            if delaySeconds > 0 {
                do { try await Task.sleep(for: .seconds(delaySeconds)) } catch { return }
            }
            guard !Task.isCancelled, let self else { return }
            self.autoUpdateTask = nil
            self.autoUpdateScheduledDelay = nil
            await self.checkAutoSubscriptionUpdates()
        }
    }

    #if os(macOS)
    private func startMacPeriodicAutoUpdateLoop() {
        macPeriodicUpdateTask?.cancel()
        macPeriodicUpdateTask = Task(priority: .utility) { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(5 * 60)) } catch { return }
                await self?.checkAutoSubscriptionUpdates()
            }
        }
    }
    #endif

    private func checkAutoSubscriptionUpdates() async {
        guard !isRunningAutoUpdate, !isBusy, let library, let scheduleStore else { return }
        isRunningAutoUpdate = true
        defer {
            isRunningAutoUpdate = false
            if pendingAutoUpdateRecheck {
                pendingAutoUpdateRecheck = false
                scheduleAutoSubscriptionCheck(reason: .periodic)
            }
        }
        let isConnected = tunnel.phase == .connected || tunnel.canDisconnect
        let now = Date()
        var dueTargets: [ProfileRecord] = []
        for profile in profiles where profile.source == .subscription {
            let policy = await scheduleStore.policy(for: profile.id)
            if policy.isDue(lastUpdatedAt: profile.updatedAt, now: now, isConnected: isConnected) {
                dueTargets.append(profile)
            }
        }
        guard !dueTargets.isEmpty else { return }
        var didUpdateAny = false
        for target in dueTargets {
            if Task.isCancelled || isBusy { break }
            do {
                try await ImportPreparation.$current.withValue(ImportPreparation()) {
                    let updated = try await library.updateSubscription(target.id, expectedRevisionID: target.revisionID)
                    didUpdateAny = true
                    if let serverHours = await library.serverUpdateIntervalHours(for: target.id) {
                        try? await scheduleStore.recordServerInterval(serverHours, for: target.id)
                    }
                    let changed = updated.revisionID != target.revisionID
                    try? await scheduleStore.recordCheckOutcome(changed ? "updated" : "notModified", at: Date(), for: target.id)
                    if changed, let preparationService {
                        if let result = try? await preparationService.buildAndPublish(target.id, target: activeRuntimeTarget, force: false) {
                            preparationProfileID = target.id
                            preparationNotice = PreparedConfiguration.compatibilityNotice(result.profile.snapshot.yaml, report: result.profile.adaptationReport)
                            if let active = tunnel.activeIdentity?.profileID, active == target.id {
                                pendingBackgroundUpdateNotice = "配置已更新，重新连接后生效。"
                            }
                        }
                    }
                }
            } catch is CancellationError {
                return
            } catch {
                try? await scheduleStore.recordCheckOutcome("failed", at: Date(), for: target.id)
            }
        }
        if didUpdateAny || !dueTargets.isEmpty {
            try? await reload()
            if didUpdateAny {
                await sync.refresh()
            }
        }
    }

    func handleDeepLink(_ url: URL) async {
        guard url.scheme?.lowercased() == "velune" else { return }
        let host = (url.host ?? "").lowercased()
        switch host {
        case "overview":
            mainSection = .overview
        case "nodes", "proxies":
            mainSection = .nodes
        case "toggle":
            await performTunnelAction(mode: .toggle)
        case "connect":
            await performTunnelAction(mode: .connect)
        case "disconnect":
            await performTunnelAction(mode: .disconnect)
        default:
            break
        }
    }

    #if os(iOS)
    func performWidgetTunnelAction(_ action: VeluneWidgetTunnelAction) async {
        switch action {
        case .connect:
            await performTunnelAction(mode: .connect)
        case .disconnect:
            await performTunnelAction(mode: .disconnect)
        case .toggle:
            await performTunnelAction(mode: .toggle)
        }
    }
    #endif

    private enum TunnelActionMode {
        case connect
        case disconnect
        case toggle
    }

    private func performTunnelAction(mode: TunnelActionMode) async {
        await load()
        await tunnel.refresh()
        mainSection = .overview
        switch mode {
        case .disconnect:
            if tunnel.canDisconnect && tunnel.phase != .disconnecting {
                await tunnel.disconnect()
            }
        case .connect:
            if !tunnel.canDisconnect {
                if canToggleTunnel {
                    await connect()
                } else if selected == nil {
                    errorMessage = AppErrorText.message(AppSetupError.noProfile)
                }
            }
        case .toggle:
            if tunnel.canDisconnect && tunnel.phase != .disconnecting {
                await tunnel.disconnect()
            } else if !tunnel.canDisconnect && canToggleTunnel {
                await connect()
            }
        }
        publishWidgetSnapshot()
    }

    func publishWidgetSnapshot() {
        #if os(iOS) && canImport(WidgetKit)
        let phaseString: String
        switch tunnel.phase {
        case .connected: phaseString = "connected"
        case .disconnecting: phaseString = "disconnecting"
        case .preparing, .starting, .connecting, .verifying, .reasserting: phaseString = "connecting"
        case .failed: phaseString = "failed"
        default: phaseString = "disconnected"
        }
        let primaryGroup = nodes.groups.first(where: { !$0.hidden && $0.name != "GLOBAL" && $0.selectable })
            ?? nodes.groups.first(where: { !$0.hidden && $0.name != "GLOBAL" })
        let snapshot = VeluneWidgetSnapshot(
            phase: phaseString,
            profileName: running?.name ?? selected?.name,
            mode: nodes.mode?.rawValue ?? "rule",
            primaryGroup: primaryGroup?.name,
            primaryNode: primaryGroup?.selected.isEmpty == false ? primaryGroup?.selected : nil
        )
        VeluneWidgetStore.saveShared(snapshot)
        WidgetCenter.shared.reloadAllTimelines()
        #endif
    }

    func vpnConfigurationChanged() async {
        #if !os(macOS)
        iosDriver.invalidateCachedManager()
        #endif
        await tunnel.refresh()
    }

    func appBecameActive() async {
        #if os(macOS)
        systemIntegration.refresh()
        await macDriver.inspectStartupState()
        if macDriver.consumeApprovedRetryFlag() {
            if macDriver.isCoreRunning, macDriver.tunEnabled, !macDriver.isTunActive {
                await setMacTunEnabled(true)
            } else if canToggleTunnel, !tunnel.canDisconnect {
                await connect()
            }
        }
        #endif
    }

    #if os(macOS)
    /// 解除主应用沙盒后，平滑拷贝旧沙盒容器中的订阅库与配置资料（保留旧目录不删除）。
    private static func migrateLegacySandboxSupportIfNeeded(to destination: URL) {
        let fm = FileManager.default
        let destinationLibrary = destination.appendingPathComponent("library", isDirectory: true)
        guard !fm.fileExists(atPath: destinationLibrary.path) else { return }
        let legacyRoot = fm.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Containers/dev.velune/Data/Library/Application Support/Velune", isDirectory: true)
        let legacyLibrary = legacyRoot.appendingPathComponent("library", isDirectory: true)
        guard fm.fileExists(atPath: legacyLibrary.path) else { return }
        do {
            try fm.createDirectory(at: destination, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            for name in ["library", "preparation", "geo-baseline", "validation", "node-uri-conversion"] {
                let src = legacyRoot.appendingPathComponent(name, isDirectory: true)
                let dst = destination.appendingPathComponent(name, isDirectory: true)
                if fm.fileExists(atPath: src.path), !fm.fileExists(atPath: dst.path) {
                    try? fm.copyItem(at: src, to: dst)
                }
            }
        } catch {
            // 迁移失败时不阻塞新安装首次启动。
        }
    }
    #endif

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
        importResourceDownloadFailed = false
        preparationProgress = nil
        defer { preparationProgress = nil }
        return await ImportPreparation.$current.withValue(ImportPreparation()) {
            await perform { library in
                let profile: ProfileRecord
                do { profile = try await action(library) }
                catch ResourcePreparationError.missingAttachment {
                    importMissingAttachment = true
                    throw ResourcePreparationError.missingAttachment
                }
                catch let error as ResourceDownloadError {
                    importResourceDownloadFailed = true
                    throw error
                }
                if try await library.selectedProfileID() == nil { try await library.select(profile.id) }
                if let serverHours = await library.serverUpdateIntervalHours(for: profile.id), let scheduleStore {
                    try? await scheduleStore.recordServerInterval(serverHours, for: profile.id)
                }
                preparationProfileID = profile.id
                if let deferredNotice = await library.takeDeferredNotice(for: profile.id) {
                    importNotice = "订阅已保存。\(deferredNotice)\n可在联网或连接后前往「配置详情」重新准备运行版本。"
                    preparationNotice = importNotice
                    return
                }
                if deferred {
                    preparationNotice = "已保存原文。请在配置资源中补齐本地附件后再连接。"
                } else if let preparationService {
                    do {
                        let outcome = try await preparationService.buildAndPublish(profile.id, target: activeRuntimeTarget, force: false) { [weak self] step in
                            Task { @MainActor in self?.preparationProgress = step }
                        }
                        preparationNotice = PreparedConfiguration.compatibilityNotice(outcome.profile.snapshot.yaml, report: outcome.profile.adaptationReport)
                    } catch {
                        preparationNotice = "配置已保存，运行版本未生成。请在配置详情或概览重试准备。"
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

    func refreshSubscriptions(_ targets: [ProfileRecord]) async {
        var updatedProfileIDs: [UUID] = []
        var shouldReloadActiveSession = false
        var hadFailure = false

        await perform { library in
            var failures: [String] = []
            defer { refreshingID = nil }
            for target in targets where target.source == .subscription {
                if Task.isCancelled { break }
                refreshingID = target.id
                do {
                    try await ImportPreparation.$current.withValue(ImportPreparation()) {
                        let updated = try await library.updateSubscription(target.id, expectedRevisionID: target.revisionID)
                        let changed = updated.revisionID != target.revisionID
                        if let scheduleStore {
                            if let serverHours = await library.serverUpdateIntervalHours(for: target.id) {
                                try? await scheduleStore.recordServerInterval(serverHours, for: target.id)
                            }
                            try? await scheduleStore.clearFailure(for: target.id)
                        }
                        if let preparationService {
                            let hasPreparedImport = await ImportPreparation.current?.hasResult == true
                            if changed || hasPreparedImport {
                                do {
                                    let result = try await preparationService.buildAndPublish(target.id, target: activeRuntimeTarget, force: false)
                                    preparationProfileID = target.id
                                    preparationNotice = PreparedConfiguration.compatibilityNotice(result.profile.snapshot.yaml, report: result.profile.adaptationReport)
                                    updatedProfileIDs.append(target.id)
                                    if let active = tunnel.activeIdentity, active.profileID == target.id {
                                        shouldReloadActiveSession = true
                                    }
                                } catch {
                                    failures.append("「\(target.name)」已更新，运行版本尚未准备完成。")
                                }
                            } else if let active = tunnel.activeIdentity, active.profileID == target.id,
                                      let ready = try? await preparationService.readySnapshot(target.id, target: activeRuntimeTarget),
                                      ready.snapshotRevisionID != active.revisionID {
                                // 远端返回 304 未变化，但本地存在尚未载入当前会话的新快照时也触发重载生效。
                                updatedProfileIDs.append(target.id)
                                shouldReloadActiveSession = true
                            }
                        }
                    }
                } catch is CancellationError { break }
                catch {
                    if let scheduleStore {
                        try? await scheduleStore.recordFailure(at: Date(), for: target.id)
                    }
                    failures.append("「\(target.name)」" + AppErrorText.message(error))
                }
            }
            if !failures.isEmpty {
                hadFailure = true
                errorMessage = failures.joined(separator: "\n")
            }
        }

        if shouldReloadActiveSession && tunnel.canDisconnect && !hadFailure {
            pendingBackgroundUpdateNotice = nil
            await tunnel.disconnect()
            await connect()
        } else {
            for id in updatedProfileIDs {
                await resourcesUpdated(id)
            }
        }
    }

    func select(_ id: UUID) async { _ = await perform { try await $0.select(id) } }

    func remove(_ ids: [UUID]) async {
        _ = await perform { library in
            for id in ids {
                if try await library.remove(id) == false { self.errorMessage = "配置已删除，部分本地数据将在稍后重试清理。" }
                do { try await self.preparationService?.remove(id) }
                catch { self.errorMessage = "配置已删除，部分准备缓存将在稍后重试清理。" }
            }
        }
    }

    @ObservationIgnored private var startupRevision: UUID?

    var activeFailureDetail: TunnelFailureDetail? {
        #if os(macOS)
        if let detail = macDriver.lastFailureDetail { return detail }
        #endif
        return tunnel.failureDetail
    }

    var tunnelFailureMessage: String? {
        #if os(macOS)
        if let notice = macDriver.networkChangedNotice { return notice }
        if let detail = macDriver.detail { return detail.userMessage }
        if let issue = macDriver.issue { return issue.message }
        if macDriver.tunEnabled || macDriver.activeBackend == .tunDaemon {
            if let detail = macDriver.tunDriver.detail { return detail.userMessage }
            if let issue = macDriver.tunDriver.issue { return issue.message }
        }
        #endif
        if let detail = tunnel.failureDetail { return detail.userMessage }
        guard let failure = tunnel.failure, failure != .unsupportedEnvironment else { return nil }
        if failure == .startFailed || failure == .providerUnreachable {
            if let sharedContainer, let startupRevision,
               let stage = TunnelStartupTrace.lastStage(in: sharedContainer, revision: startupRevision) {
                return "连接未完成。扩展最后报告的步骤是「\(stage.title)」。"
            }
        }
        return AppErrorText.message(failure)
    }

    /// 显式准备当前选中配置的运行版本（用于首次未就绪或缓存损坏恢复），不触发连接。
    func prepareSelectedForConnection() async -> Bool {
        guard !isBusy, let id = selectedID, let preparationService else { return false }
        isBusy = true
        errorMessage = nil
        preparationProgress = .planning
        defer { isBusy = false; preparationProgress = nil }
        do {
            let outcome = try await preparationService.buildAndPublish(id, target: activeRuntimeTarget, force: false) { [weak self] step in
                Task { @MainActor in self?.preparationProgress = step }
            }
            preparationProfileID = id
            preparationNotice = PreparedConfiguration.compatibilityNotice(outcome.profile.snapshot.yaml, report: outcome.profile.adaptationReport)
            await refreshSelectedReadiness()
            return true
        } catch is CancellationError {
            return false
        } catch {
            errorMessage = AppErrorText.message(error)
            await refreshSelectedReadiness()
            return false
        }
    }

    #if os(macOS)
    /// 独立开关 macOS 系统代理（运行中热开关，不退出代理核心）。
    func setMacSystemProxyEnabled(_ enabled: Bool) async {
        _ = await macDriver.setSystemProxyEnabledLive(enabled)
        syncAppPreferencesToRuntime()
        await refreshSelectedReadiness()
    }

    /// 独立开关 macOS TUN 模式（已由守护进程托管时零重启热切换；首次从进程内升级时自动准备 TUN 快照）。
    func setMacTunEnabled(_ enabled: Bool) async {
        if !enabled {
            _ = await macDriver.setTunEnabledLive(false)
            syncAppPreferencesToRuntime()
            await refreshSelectedReadiness()
            return
        }
        guard MacProxyDriver.isTunDaemonEmbedded else { return }
        systemIntegration.refresh()
        if systemIntegration.tunDaemonStatus != .enabled {
            await systemIntegration.registerTunDaemon()
            systemIntegration.refresh()
            if systemIntegration.tunDaemonStatus != .enabled {
                macDriver.tunEnabled = true
                if systemIntegration.tunDaemonStatus == .requiresApproval {
                    macDriver.tunDriver.armPendingApprovalRetry()
                }
                await refreshSelectedReadiness()
                return
            }
        }
        if macDriver.isCoreRunning && macDriver.activeBackend == .inProcess {
            guard let upgradeIdentity = await prepareTunUpgradeIdentity() else {
                await refreshSelectedReadiness()
                return
            }
            _ = await macDriver.setTunEnabledLive(true, upgradeIdentity: upgradeIdentity)
        } else {
            _ = await macDriver.setTunEnabledLive(true)
        }
        syncAppPreferencesToRuntime()
        await refreshSelectedReadiness()
    }

    /// 当核心正在进程内运行时，提前为当前运行配置编译并激活 `.appleTunnel` 快照以供无缝升级至 TUN 守护进程。
    private func prepareTunUpgradeIdentity() async -> TunnelIdentity? {
        guard let preparationService, let sharedContainer,
              let targetProfileID = tunnel.activeIdentity?.profileID ?? selectedID else {
            errorMessage = AppErrorText.message(AppSetupError.noProfile)
            return nil
        }
        do {
            var build: ReadyRuntimeBuild
            do {
                build = try await preparationService.readySnapshot(targetProfileID, target: .appleTunnel)
            } catch PreparationCacheError.missing, PreparationCacheError.versionMismatch, PreparationCacheError.corrupted {
                preparationProgress = .planning
                defer { preparationProgress = nil }
                _ = try await preparationService.buildAndPublish(targetProfileID, target: .appleTunnel, force: false) { [weak self] step in
                    Task { @MainActor in self?.preparationProgress = step }
                }
                build = try await preparationService.readySnapshot(targetProfileID, target: .appleTunnel)
            }
            let store = SnapshotStore(container: sharedContainer)
            try await store.saveCandidateFromLocations(
                profileID: targetProfileID,
                revisionID: build.snapshotRevisionID,
                sourceRevisionID: build.sourceRevisionID,
                yaml: build.yaml,
                resourceLocations: build.geoResourceLocations
            )
            try await store.setCandidatePointer(build.snapshotRevisionID)
            try await store.activate(build.snapshotRevisionID)
            return TunnelIdentity(profileID: targetProfileID, revisionID: build.snapshotRevisionID)
        } catch {
            errorMessage = AppErrorText.message(error)
            return nil
        }
    }

    /// 在当前页面直接注册并启用 macOS TUN 后台服务；核心运行中则直接热开 TUN，未运行时按需自动连接。
    func prepareAndActivateTunService(connectWhenReady: Bool = true) async {
        systemIntegration.refresh()
        if systemIntegration.tunDaemonStatus != .enabled {
            await systemIntegration.registerTunDaemon()
            systemIntegration.refresh()
        }
        if systemIntegration.tunDaemonStatus == .enabled {
            macDriver.tunDriver.clearPendingApprovalRetry()
            if macDriver.isCoreRunning && !macDriver.isTunActive {
                await setMacTunEnabled(true)
            } else if connectWhenReady, !tunnel.canDisconnect, selected != nil {
                await connect()
            }
        } else if systemIntegration.tunDaemonStatus == .requiresApproval {
            macDriver.tunDriver.armPendingApprovalRetry()
        }
    }
    #endif

    func connect() async {
        #if os(macOS)
        if macDriver.tunEnabled {
            systemIntegration.refresh()
            if systemIntegration.tunDaemonStatus != .enabled {
                await systemIntegration.registerTunDaemon()
                systemIntegration.refresh()
                if systemIntegration.tunDaemonStatus != .enabled {
                    if systemIntegration.tunDaemonStatus == .requiresApproval {
                        macDriver.tunDriver.armPendingApprovalRetry()
                    }
                    return
                }
            }
        }
        #endif
        startupRevision = nil
        activeAttemptSnapshotID = nil
        pendingStaleRefreshProfileID = nil
        pendingBackgroundUpdateNotice = nil
        guard let library, let preparationService, let id = selectedID, let record = selected else {
            errorMessage = AppErrorText.message(AppSetupError.noProfile)
            return
        }
        guard let sharedContainer else {
            errorMessage = AppErrorText.message(AppSetupError.sharedContainerMissing)
            return
        }
        let target = activeRuntimeTarget
        // 快速路径：只读加载已发布版本；绝不在点击连接时等待订阅、Geo、目录或测速。
        var build: ReadyRuntimeBuild
        let hitReason: CacheHitReason
        do {
            build = try await preparationService.readySnapshot(id, target: target)
            hitReason = build.isStale ? .staleAllowed : .exactMatch
        } catch PreparationCacheError.missing, PreparationCacheError.versionMismatch, PreparationCacheError.corrupted {
            // 仅当完全没有匹配版本时，显式构建一次并展示分阶段进度；已有可用版本永不走这里。
            guard await prepareSelectedForConnection() else { return }
            do {
                build = try await preparationService.readySnapshot(id, target: target)
                hitReason = .miss
            } catch {
                errorMessage = AppErrorText.message(error)
                return
            }
        } catch {
            errorMessage = AppErrorText.message(error)
            return
        }

        let context = ConnectionAttemptContext(
            cacheHitReason: hitReason,
            authorizationRequired: false,
            resourceCount: build.resourceCount,
            resourceBytes: build.resourceTotalBytes,
            buildVersion: Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String,
            runtimeVersionID: build.snapshotRevisionID
        )
        if build.isStale {
            pendingStaleRefreshProfileID = id
        }
        do {
            try await tunnel.connect(context: context) { [self] in
                guard try await library.records().first(where: { $0.id == id })?.revisionID == record.revisionID else {
                    throw ProfileLibraryError.revisionConflict
                }
                try Task.checkCancellation()
                preparationProfileID = id
                preparationNotice = build.report?.compatibilityNotice ?? PreparedConfiguration.compatibilityNotice(build.yaml)
                let store = SnapshotStore(container: sharedContainer)
                try await store.saveCandidateFromLocations(
                    profileID: id,
                    revisionID: build.snapshotRevisionID,
                    sourceRevisionID: build.sourceRevisionID,
                    yaml: build.yaml,
                    resourceLocations: build.geoResourceLocations
                )
                try Task.checkCancellation()
                try await store.setCandidatePointer(build.snapshotRevisionID)
                try await store.activate(build.snapshotRevisionID)
                activeAttemptSnapshotID = build.snapshotRevisionID
                startupRevision = build.snapshotRevisionID
                return TunnelIdentity(profileID: id, revisionID: build.snapshotRevisionID)
            }
        } catch is CancellationError {
            // 收尾与回滚已由 tunnel.onAttemptFinished 统一触发。
        } catch {
            // 连接错误已统一就地展示在概览/菜单栏的 failureDetail 中，不再重复弹出全局 Alert。
        }
    }

    private func handleSessionConfirmed(_ identity: TunnelIdentity) async {
        guard let sharedContainer else { return }
        let store = SnapshotStore(container: sharedContainer)
        try? await store.markConfirmedGood(identity.revisionID)
        _ = try? await store.prune(retaining: [identity.revisionID])
        activeAttemptSnapshotID = nil
        coreSettingsDirtyForActiveSession = false
        publishWidgetSnapshot()
        scheduleAutoSubscriptionCheck(reason: .connected)
        #if os(iOS)
        iosUpdater.checkIfDue()
        #endif
        // 连接确认稳定后，若使用超过 1 小时的本地缓存，异步后台刷新候选（失败不影响当前会话）。
        if let staleID = pendingStaleRefreshProfileID, staleID == identity.profileID, let preparationService {
            pendingStaleRefreshProfileID = nil
            let target = activeRuntimeTarget
            backgroundRefreshTask?.cancel()
            backgroundRefreshTask = Task(priority: .utility) { [weak self] in
                do {
                    _ = try await preparationService.buildAndPublish(staleID, target: target, force: true)
                    await MainActor.run {
                        self?.pendingBackgroundUpdateNotice = "配置已更新，重新连接后生效。"
                    }
                } catch {
                    // 后台更新失败绝不改变当前已确认会话。
                }
            }
        }
    }

    private func handleAttemptFailedOrCancelled(_ revision: UUID?) async {
        guard let sharedContainer else { return }
        let candidateID = revision ?? activeAttemptSnapshotID
        activeAttemptSnapshotID = nil
        pendingStaleRefreshProfileID = nil
        let store = SnapshotStore(container: sharedContainer)
        if let candidateID {
            await store.clearCandidatePointer(ifMatches: candidateID)
            if !tunnel.systemStatus.isActive,
               FileManager.default.fileExists(atPath: sharedContainer.appendingPathComponent("previous-snapshot.json").path) {
                do { _ = try await store.rollback(ifActiveRevisionID: candidateID) }
                catch { errorMessage = "连接未完成，上一份运行配置的恢复也未完成，请重新选择配置后重试。" }
            }
        }
        _ = try? await store.prune()
    }

    func performRecoveryAction(_ action: FailureRecoveryAction) async {
        switch action {
        case .openLoginItemsSettings:
            #if os(macOS)
            macDriver.showApproval(attemptID: tunnel.currentAttemptID)
            #endif
        case .openVPNSettings:
            #if os(iOS)
            if let url = URL(string: "App-prefs:VPN") { await UIApplicationOpen(url) }
            #elseif os(macOS)
            if let url = URL(string: "x-apple.systempreferences:com.apple.Network-Settings.extension") {
                NSWorkspace.shared.open(url)
            }
            #endif
        case .openNetworkSettings:
            #if os(macOS)
            if let url = URL(string: "x-apple.systempreferences:com.apple.Network-Settings.extension") {
                NSWorkspace.shared.open(url)
            }
            #endif
        case .retryRestoreProxy:
            #if os(macOS)
            if macDriver.pendingRecoveryLease != nil {
                _ = await macDriver.recoverPendingLease()
            } else {
                await tunnel.disconnect()
            }
            #endif
        case .retryResources:
            _ = await prepareSelectedForConnection()
        case .switchNodeOrCheckNetwork:
            mainSection = .nodes
        case .retryConnect:
            await connect()
        case .resolveConflict, .none:
            break
        }
    }

    func loadProfileSourceYAML(_ profileID: UUID) async throws -> String {
        guard let library else { throw ProfileLibraryError.fileUnavailable }
        let content = try await library.content(for: profileID)
        return String(decoding: content, as: UTF8.self)
    }

    func loadRuntimeYAML(for profileID: UUID) async -> RuntimeYAMLResult {
        if let active = tunnel.activeIdentity, active.profileID == profileID, let container = sharedContainer {
            let readTask = Task.detached(priority: .userInitiated) {
                try SnapshotReader.configuration(for: active.revisionID, in: container)
            }
            if let snapshot = try? await readTask.value {
                return .loaded(
                    text: String(decoding: snapshot.yaml, as: UTF8.self),
                    title: "当前运行配置",
                    notice: "这是内核正在执行的实际配置。已合并入站端口、DNS、Geo 与规则适配，可能与订阅下载的原文不同。"
                )
            }
        }
        if let service = preparationService {
            let target = activeRuntimeTarget
            if let build = try? await service.readySnapshot(profileID, target: target) {
                return .loaded(
                    text: String(decoding: build.yaml, as: UTF8.self),
                    title: "已准备的运行配置",
                    notice: "当前未运行此配置；以下为最近一次编译生成的运行配置（已合并端口、DNS 与规则适配，可能与订阅原文不同）。"
                )
            }
        }
        return .unavailable("尚未生成运行配置，请先连接或完成配置资源准备后再查看。")
    }

    #if os(macOS)
    /// 将当前运行配置导出为与内部快照物理隔离的只读锁定副本，并在访达中打开所在目录高亮选中。
    /// 返回 nil 表示成功，返回字符串为面向用户的错误提示。
    func revealReadOnlyRuntimeConfigInFinder(for profileID: UUID) async -> String? {
        let result = await loadRuntimeYAML(for: profileID)
        let yamlText: String
        let titleText: String
        switch result {
        case .loaded(let text, let title, _):
            yamlText = text
            titleText = title
        case .unavailable(let message):
            return message
        }
        guard let baseDir = appSupportDirectory ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?.appendingPathComponent("Velune") else {
            return "无法定位应用数据目录。"
        }
        let previewDir = baseDir.appendingPathComponent("runtime-preview", isDirectory: true)
        let fileURL = previewDir.appendingPathComponent("current-runtime-config.yaml")
        let header = """
        # 微澜 Velune 只读运行配置副本（\(titleText)，仅用于查看，请勿修改）
        # 说明：本文件已设为只读并加锁；内核实际执行受校验保护的内部快照，改动本文件不会影响运行。

        """
        let payload = Data((header + yamlText).utf8)
        do {
            let fm = FileManager.default
            try fm.createDirectory(at: previewDir, withIntermediateDirectories: true)
            if fm.fileExists(atPath: fileURL.path) {
                try? fm.setAttributes([.immutable: false], ofItemAtPath: fileURL.path)
                try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
            }
            try payload.write(to: fileURL, options: .atomic)
            try fm.setAttributes([.posixPermissions: 0o444], ofItemAtPath: fileURL.path)
            // 尽力设置 macOS 用户不可变标记（uchg），访达显示锁定图标且编辑器无法直接覆盖保存。
            try? fm.setAttributes([.immutable: true], ofItemAtPath: fileURL.path)
            NSWorkspace.shared.activateFileViewerSelecting([fileURL])
            return nil
        } catch {
            return "导出只读运行配置副本失败，请检查磁盘权限后重试。"
        }
    }

    func openAppDataDirectoryInFinder() {
        guard let baseDir = appSupportDirectory ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?.appendingPathComponent("Velune") else {
            return
        }
        try? FileManager.default.createDirectory(at: baseDir, withIntermediateDirectories: true)
        NSWorkspace.shared.open(baseDir)
    }

    func openSystemNetworkSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.Network-Settings.extension") {
            NSWorkspace.shared.open(url)
        }
    }
    #endif

    func updateSubscriptionURL(_ profileID: UUID, urlString: String) async -> Bool {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let parsed = try? SubscriptionAddress.parse(trimmed) else {
            errorMessage = "请输入有效的 HTTPS 订阅链接。"
            return false
        }
        return await perform { try await $0.updateSubscriptionURL(profileID, to: parsed) }
    }

    func copyTextToPasteboard(_ text: String) {
        #if os(macOS)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        #elseif canImport(UIKit)
        UIPasteboard.general.string = text
        #endif
    }

    func lifecycleSummaryLines() -> [String] {
        guard let sharedContainer else { return [] }
        return TunnelLifecycleJournal.formatSummaryLines(in: sharedContainer)
    }

    func copyLifecycleJournal() {
        let text: String
        if let sharedContainer {
            text = TunnelLifecycleJournal.formatSummary(in: sharedContainer)
        } else {
            text = "暂无扩展生命周期黑匣子记录。"
        }
        copyTextToPasteboard(text)
    }

    func clearLifecycleJournal() {
        guard let sharedContainer else { return }
        TunnelLifecycleJournal.clear(in: sharedContainer)
    }

    func copySanitizedDiagnostics() {
        #if os(macOS)
        let platform = DiagnosticEnvironment.Platform.macOS
        #else
        let platform = DiagnosticEnvironment.Platform.iOS
        #endif
        let environment = DiagnosticEnvironment(
            platform: platform,
            os: ProcessInfo.processInfo.operatingSystemVersion,
            appVersion: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
            buildVersion: Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String
        )
        let report = DiagnosticReport(
            environment: environment,
            host: diagnosticState,
            snapshot: nil,
            current: tunnel.confirmedSession,
            recentAttempt: tunnel.lastAttempt,
            lifecycleTimeline: lifecycleSummaryLines()
        )
        let text = report.clipboardSummary()
        copyTextToPasteboard(text)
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
            if let scheduleStore {
                try? await scheduleStore.prune(validProfileIDs: Set(latestProfiles.map(\.id)))
                subscriptionPolicies = await scheduleStore.allPolicies()
            }
            libraryPresentationReady = true
        } catch {
            libraryPresentationReady = false; runningLibraryState = .unchanged
            throw error
        }
        await nodeCollection.refresh()
        await refreshRunningLibraryState()
        await refreshSelectedReadiness()
    }
}

#if os(macOS)
import AppKit
#elseif canImport(UIKit)
import UIKit
@MainActor private func UIApplicationOpen(_ url: URL) async {
    await UIApplication.shared.open(url)
}
#endif

private enum AppSetupError: Error, Equatable { case noProfile, sharedContainerMissing }

enum AppErrorText {
    static func message(_ error: any Error) -> String {
        if let issue = error as? ConfigurationIssue { return issue.errorDescription ?? "配置未通过检查。" }
        if let error = error as? CoreProfileValidationError { return error.errorDescription ?? "配置未通过检查。" }
        if let error = error as? ResourcePreparationError { return error.errorDescription ?? "资源准备失败。" }
        if let error = error as? ResourceDownloadError {
            let kindLabel: String
            switch error.kind {
            case "proxy": kindLabel = "节点资源"
            case "rule": kindLabel = "规则资源"
            case "geodata": kindLabel = "Geo 数据库"
            default: kindLabel = "外部资源"
            }
            let hostText = error.host.map { "（\($0)）" } ?? ""
            return "订阅正文已获取，但\(kindLabel)「\(error.name)」\(hostText)下载失败：\(AppErrorText.message(error.underlying))"
        }
        if let error = error as? SubscriptionDownloadError {
            switch error {
            case .secureTransportRequired: return "系统要求安全连接，请使用 HTTPS 订阅地址。"
            case .httpStatus(let code):
                if code == 502 || code == 503 || code == 504 {
                    return "服务器或代理网关返回错误（\(code)），已自动尝试直连与重试仍未成功。请稍后再试，或检查订阅服务状态与其他代理软件设置。"
                }
                return "服务返回错误（\(code)），请稍后更新。"
            case .oversized: return "下载内容超过容量限制。"
            case .invalidURL: return "请检查订阅地址与请求设置。"
            case .empty: return "服务器返回了空内容，请检查订阅地址是否有效。"
            case .unsafeRedirect: return "重定向地址不安全（不支持从 HTTPS 降级为 HTTP），请检查订阅地址。"
            case .networkError(let code):
                return "下载失败（\(urlErrorSummary(code))，代码 \(code)），请检查网络或当前代理状态。"
            case .transport:
                return "下载失败，请检查网络或稍后重试。"
            }
        }
        if let error = error as? ProfileLibraryError {
            switch error {
            case .invalidName: return "请输入不超过 120 字的配置名称。"
            case .revisionConflict: return "配置在操作期间已变化，请重新打开后重试。"
            case .remoteReadOnly: return "请先复制为本地配置，再进行编辑。"
            case .deferredValidationUnavailable: return "当前校验器不支持稍后准备资源，请使用默认导入检查。"
            case .credentialsUnavailable: return "无法访问本机钥匙串，请检查系统解锁与签名状态。"
            case .sourceCredentialsMissing: return "找不到该订阅的原始链接（可能保存在旧版开发签名钥匙串中）。请在「配置」页点击「编辑」并在「新订阅链接」中重新粘贴一次订阅地址即可恢复更新。"
            case .notFound: return "这份配置已被删除。"
            default: return "无法保存配置，请检查文件或稍后重试。"
            }
        }
        if let cacheError = error as? PreparationCacheError {
            switch cacheError {
            case .missing: return "尚未生成运行配置缓存，请先准备配置资源。"
            case .versionMismatch: return "运行配置缓存版本已过期，请重新准备配置。"
            case .corrupted, .invalidEntry: return "运行配置缓存损坏，请重新准备配置。"
            case .exceedsLimit: return "运行配置缓存超过容量限制，请精简资源后重试。"
            case .busy: return "配置缓存正忙，请稍后重试。"
            }
        }
        if let snapshotError = error as? SnapshotError {
            return "运行快照读写失败（\(snapshotError)），请重新连接或重试。"
        }
        #if os(macOS)
        if let issue = error as? ProxyResult { return issue.message }
        if let issue = error as? TunDaemonResult { return issue.message }
        #endif
        if let error = error as? TunnelControlError {
            switch error {
            case .unsupportedEnvironment: return "模拟器可验证配置管理，系统隧道需要在真实设备上验证。"
            case .extensionApprovalRequired: return "请在系统设置中允许 Velune 网络扩展；若系统提示重启，请先完成重启。"
            case .providerMismatch: return "运行中的配置与本次请求不一致，请断开后重试。"
            case .startFailed: return "VPN 未能启动。请检查系统 VPN 配置、网络及扩展授权后重试。"
            case .preferencesUnavailable: return "无法保存或读取 VPN 配置，请在系统设置中检查 Velune 的 VPN 授权。"
            case .providerUnreachable: return "无法联系隧道扩展，请断开后重试。"
            case .busy: return "连接操作仍在进行，请稍候。"
            default: return "连接未完成，请检查系统 VPN 授权与网络后重试。"
            }
        }
        if let error = error as? AppSetupError {
            return error == .noProfile ? "请先导入并选择一份配置。" : "共享容器不可用，请检查 App Group 签名能力。"
        }
        let nsError = error as NSError
        if nsError.domain == NSCocoaErrorDomain || nsError.domain == NSPOSIXErrorDomain {
            return "操作未完成（\(nsError.domain) \(nsError.code)），请稍后重试。"
        }
        return "操作未完成，请稍后重试。"
    }

    private static func urlErrorSummary(_ code: Int) -> String {
        switch URLError.Code(rawValue: code) {
        case .timedOut: return "连接超时"
        case .cannotFindHost, .dnsLookupFailed: return "无法解析主机"
        case .cannotConnectToHost: return "无法连接服务器"
        case .networkConnectionLost: return "连接中断"
        case .notConnectedToInternet: return "当前无网络连接"
        case .secureConnectionFailed, .serverCertificateUntrusted, .serverCertificateHasBadDate,
             .serverCertificateNotYetValid, .serverCertificateHasUnknownRoot:
            return "TLS 安全连接失败"
        case .dataNotAllowed: return "系统限制使用当前网络"
        case .internationalRoamingOff: return "数据漫游已关闭"
        case .cannotLoadFromNetwork: return "无法从网络加载"
        default: return "网络错误"
        }
    }
}
