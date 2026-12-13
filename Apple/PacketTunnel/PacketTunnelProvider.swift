import Foundation
import Network
import NetworkExtension

private enum TunnelSetupError: Error {
    case missingConfiguration
    case noPhysicalInterface
}

final class PacketTunnelProvider: NEPacketTunnelProvider, @unchecked Sendable {
    private let lifecycle: TunnelLifecycle
    private let controls: ProviderControlService

    override init() {
        let lifecycle = TunnelLifecycle()
        self.lifecycle = lifecycle
        controls = ProviderControlService(lifecycle: lifecycle)
        super.init()
    }

    nonisolated(nonsending) override func startTunnel(options: [String: NSObject]? = nil) async throws {
        let token = try lifecycle.begin()
        var pendingRuntime: PacketRuntime?
        var pendingRouting: DeviceRoutingRuntime?
        do {
            guard let configuration = protocolConfiguration as? NETunnelProviderProtocol,
                  let group = configuration.providerConfiguration?["appGroup"] as? String,
                  group == TunnelIdentifiers.appGroup,
                  let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group)
            else { throw TunnelSetupError.missingConfiguration }
            // 只读取共享容器内的固定快照，不接受来自 URL 或启动参数的任意文件路径。
            let snapshot = try SnapshotReader.activeConfiguration(in: container)
            if let profile = options?["profileID"] as? String, let revision = options?["revisionID"] as? String {
                guard UUID(uuidString: profile) == snapshot.profileID, UUID(uuidString: revision) == snapshot.revisionID else {
                    throw TunnelSetupError.missingConfiguration
                }
            } else if options?["profileID"] != nil || options?["revisionID"] != nil {
                throw TunnelSetupError.missingConfiguration
            }
            let identity = TunnelIdentity(profileID: snapshot.profileID, revisionID: snapshot.revisionID)
            let content = snapshot.yaml
            let interface = try await physicalInterface()
            let runtime = try PacketRuntime(
                configuration: content,
                directory: container.appendingPathComponent("runtime", isDirectory: true),
                outboundInterface: interface, resourceLocations: snapshot.runtimeResources
            )
            guard runtime.dnsReady else { runtime.stop(); throw PacketRuntimeError.invalidConfiguration }
            pendingRuntime = runtime
            let preparation = snapshot.sourceRevisionID.map { RoutingPreparationIdentity(sourceRevisionID: $0, yaml: snapshot.yaml) }
            let routing = DeviceRoutingRuntime(core: runtime, store: DeviceRoutingStore(container: container),
                                              profileID: snapshot.profileID, preparation: preparation)
            pendingRouting = routing
            guard lifecycle.register(runtime, routing: routing, identity: identity, token: token) else { throw CancellationError() }
            let settings = NEPacketTunnelNetworkSettings(tunnelRemoteAddress: "192.0.2.1")
            let ipv4 = NEIPv4Settings(addresses: ["198.18.0.1"], subnetMasks: ["255.255.255.252"])
            ipv4.includedRoutes = [NEIPv4Route.default()]
            settings.ipv4Settings = ipv4
            let ipv6 = NEIPv6Settings(addresses: ["fdfe:dcba:9877::1"], networkPrefixLengths: [126])
            ipv6.includedRoutes = [NEIPv6Route.default()]
            settings.ipv6Settings = ipv6
            let dns = NEDNSSettings(servers: ["198.18.0.2"])
            dns.matchDomains = [""]
            settings.dnsSettings = dns
            settings.mtu = 1500
            try await setTunnelNetworkSettings(settings)
            let created = PacketPump(flow: packetFlow, runtime: runtime) { [weak self] in
                self?.lifecycle.markUnhealthy()
                self?.cancelTunnelWithError(PacketRuntimeError.stopped)
            }
            guard lifecycle.activate(created, token: token) else { throw CancellationError() }
            created.start()
        } catch {
            if let pendingRouting { pendingRouting.stop() } else { pendingRuntime?.stop() }
            try? await setTunnelNetworkSettings(nil)
            lifecycle.finishFailedStart(token: token)
            throw error
        }
    }

    nonisolated(nonsending) override func stopTunnel(with reason: NEProviderStopReason) async {
        lifecycle.beginStop()
        try? await setTunnelNetworkSettings(nil)
        lifecycle.finishStop()
    }

    override func handleAppMessage(_ messageData: Data, completionHandler: ((Data?) -> Void)? = nil) {
        controls.handle(messageData, completion: completionHandler)
    }

    private func physicalInterface() async throws -> String {
        let monitor = NWPathMonitor()
        let once = PathCompletionGate()
        return try await withCheckedThrowingContinuation { continuation in
            monitor.pathUpdateHandler = { path in
                guard once.claim() else { return }
                monitor.cancel()
                let physical = path.availableInterfaces.first {
                    $0.type == .wifi || $0.type == .cellular || $0.type == .wiredEthernet
                }
                guard path.status == .satisfied, let physical else {
                    continuation.resume(throwing: TunnelSetupError.noPhysicalInterface)
                    return
                }
                continuation.resume(returning: physical.name)
            }
            let queue = DispatchQueue(label: "dev.velune.initial-path")
            monitor.start(queue: queue)
            queue.asyncAfter(deadline: .now() + 10) {
                guard once.claim() else { return }
                monitor.cancel()
                continuation.resume(throwing: TunnelSetupError.noPhysicalInterface)
            }
        }
    }
}

private final class PathCompletionGate: @unchecked Sendable {
    private let lock = NSLock()
    private var completed = false
    func claim() -> Bool {
        lock.withLock {
            guard !completed else { return false }
            completed = true
            return true
        }
    }
}
