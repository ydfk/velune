import CloudKit
import Foundation
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

struct HostSyncSetup {
    let manager: any LibrarySyncManaging
    let synthetic: Bool
    let outboxRoot: URL
}
enum HostSyncFactory {
    static func make(library: ProfileLibrary, root: URL) throws -> HostSyncSetup {
        #if DEBUG && targetEnvironment(simulator)
        if ProcessInfo.processInfo.environment["VELUNE_UI_TEST_SYNC"] == "1",
           UUID(uuidString: ProcessInfo.processInfo.environment["VELUNE_UI_TEST_ROOT"] ?? "") != nil {
            return HostSyncSetup(manager: try SyntheticSyncSetup.make(library: library, root: root), synthetic: true, outboxRoot: root.appendingPathComponent("synthetic-outbox"))
        }
        #endif
        #if VELUNE_CLOUD_SYNC && !targetEnvironment(simulator)
        guard let identifier = Bundle.main.object(forInfoDictionaryKey: "VeluneCloudContainer") as? String, identifier.hasPrefix("iCloud."),
              let group = Bundle.main.object(forInfoDictionaryKey: "VeluneSyncKeychainGroup") as? String,
              !group.isEmpty, !group.contains("$(") else { return HostSyncSetup(manager: UnavailableLibrarySyncManager(), synthetic: false, outboxRoot: root.appendingPathComponent("sync")) }
        let deferred = DeferredLibrarySyncManager(library: library) {
            let container = CKContainer(identifier: identifier)
            let bootstrap = SyncBootstrapCoordinator(directory: CloudBootstrapDirectory(container: container),
                vault: KeychainSyncKeyVault(accessGroup: group))
            return LibrarySyncManager(library: library, bootstrap: bootstrap, root: root.appendingPathComponent("sync")) { store, inbound in
                HostCloudTransport(container: container, store: store, inbound: inbound, root: root.appendingPathComponent("sync-assets"))
            }
        }
        return HostSyncSetup(manager: deferred, synthetic: false, outboxRoot: root.appendingPathComponent("sync"))
        #else
        return HostSyncSetup(manager: UnavailableLibrarySyncManager(), synthetic: false, outboxRoot: root.appendingPathComponent("sync"))
        #endif
    }
}

// 不允许把现有资料区缺失自动当作首次创建；引导发布描述前创建新候选的资料区。
actor HostCloudTransport: LibrarySyncTransport {
    private let container: CKContainer
    private let driver: CloudSyncEngineDriver
    init(container: CKContainer, store: SyncOutboxStore, inbound: any SyncCandidateIngesting, root: URL) {
        self.container = container; driver = CloudSyncEngineDriver(store: store, stagingRoot: root, ingestor: inbound)
    }
    func start() async throws {
        #if VELUNE_CLOUD_SYNC && !targetEnvironment(simulator)
        // 仅在用户启用或恢复已有同意后注册静默通知；不请求提示音、横幅或角标授权。
        await MainActor.run {
            #if os(iOS)
            UIApplication.shared.registerForRemoteNotifications()
            #elseif os(macOS)
            NSApplication.shared.registerForRemoteNotifications()
            #endif
        }
        #endif
        try await driver.start(container: container)
    }
    func synchronizeNow() async throws { try await driver.synchronizeNow() }
    func refreshPending() async throws { try await driver.refreshPending() }
    func status() async -> CloudSyncDriverStatus { await driver.status() }
    func stop() async { await driver.stop() }
}
