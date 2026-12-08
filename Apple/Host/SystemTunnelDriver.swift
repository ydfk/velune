import Foundation
import NetworkExtension

@MainActor final class SystemTunnelDriver: TunnelDriving, CoreControlling {
    private var manager: NETunnelProviderManager?
    #if os(macOS)
    private let activator = MacExtensionActivator()
    #endif

    func currentStatus() async throws -> SystemTunnelStatus {
        #if targetEnvironment(simulator)
        throw TunnelControlError.unsupportedEnvironment
        #else
        let manager = try await existingManager()
        return Self.status(manager?.connection.status ?? .invalid)
        #endif
    }

    func configure() async throws {
        #if targetEnvironment(simulator)
        throw TunnelControlError.unsupportedEnvironment
        #else
        #if os(macOS)
        try await activator.activate()
        #endif
        let manager = try await existingManager() ?? NETunnelProviderManager()
        guard !Self.status(manager.connection.status).isActive else { throw TunnelControlError.busy }
        let configuration = NETunnelProviderProtocol()
        configuration.providerBundleIdentifier = TunnelIdentifiers.providerBundleID
        configuration.serverAddress = "Velune"
        configuration.providerConfiguration = ["appGroup": TunnelIdentifiers.appGroup]
        manager.protocolConfiguration = configuration
        manager.localizedDescription = "Velune"
        manager.isEnabled = true
        manager.isOnDemandEnabled = false
        do {
            try await manager.saveToPreferences()
            try await manager.loadFromPreferences()
        } catch { throw TunnelControlError.preferencesUnavailable }
        self.manager = manager
        #endif
    }

    func start(_ identity: TunnelIdentity) async throws {
        guard let session = manager?.connection as? NETunnelProviderSession else { throw TunnelControlError.preferencesUnavailable }
        do {
            try session.startTunnel(options: [
                "profileID": identity.profileID.uuidString as NSString,
                "revisionID": identity.revisionID.uuidString as NSString
            ])
        } catch { throw TunnelControlError.startFailed }
    }

    func stop() async {
        #if !targetEnvironment(simulator)
        let existing = try? await existingManager()
        (existing?.connection as? NETunnelProviderSession)?.stopTunnel()
        #endif
    }

    func report() async throws -> ProviderReport {
        try await exchange(TunnelRequest(), timeoutSeconds: 3).report
    }

    func control(_ request: CoreControlRequest, session: ProviderReport) async throws -> CoreControlReply {
        _ = try CoreControlCodec.encode(request)
        guard session.isReady else { throw CoreControlFailure.notRunning }
        let envelope = TunnelRequest(command: .control, sessionID: session.sessionID, identity: session.identity, control: request)
        let reply = try await exchange(envelope, timeoutSeconds: request.command == .delay ? 6 : 3)
        if let failure = reply.failure {
            throw failure == .busy ? CoreControlFailure.busy : CoreControlFailure.notRunning
        }
        guard let control = reply.control else { throw TunnelMessageError.invalidMessage }
        try control.validate(for: request)
        return control
    }

    private func exchange(_ request: TunnelRequest, timeoutSeconds: Double) async throws -> TunnelReply {
        try Task.checkCancellation()
        guard let session = manager?.connection as? NETunnelProviderSession,
              session.status == .connected else { throw TunnelControlError.providerUnreachable }
        let encoded = try TunnelMessageCodec.encode(request)
        let gate = ProviderReplyGate()
        let timeout = Task {
            do { try await Task.sleep(for: .seconds(timeoutSeconds)) }
            catch { return }
            gate.finish(.failure(TunnelControlError.providerUnreachable))
        }
        defer { timeout.cancel() }
        let response: Data = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                gate.install(continuation)
                do {
                    try Task.checkCancellation()
                    try session.sendProviderMessage(encoded) { content in
                        guard let content, content.count <= TunnelMessageCodec.maximumBytes else {
                            gate.finish(.failure(TunnelControlError.providerUnreachable))
                            return
                        }
                        gate.finish(.success(content))
                    }
                } catch { gate.finish(.failure(TunnelControlError.providerUnreachable)) }
            }
        } onCancel: { gate.finish(.failure(CancellationError())) }
        return try TunnelMessageCodec.reply(from: response, matching: request)
    }

    private func existingManager() async throws -> NETunnelProviderManager? {
        if let manager { return manager }
        let managers: [NETunnelProviderManager]
        do { managers = try await NETunnelProviderManager.loadAllFromPreferences() }
        catch { throw TunnelControlError.preferencesUnavailable }
        let matching = managers.filter {
            ($0.protocolConfiguration as? NETunnelProviderProtocol)?.providerBundleIdentifier == TunnelIdentifiers.providerBundleID
        }
        guard matching.count <= 1 else { throw TunnelControlError.preferencesUnavailable }
        manager = matching.first
        return manager
    }

    private static func status(_ status: NEVPNStatus) -> SystemTunnelStatus {
        switch status {
        case .invalid: return .invalid
        case .disconnected: return .disconnected
        case .connecting: return .connecting
        case .connected: return .connected
        case .reasserting: return .reasserting
        case .disconnecting: return .disconnecting
        @unknown default: return .invalid
        }
    }
}

private final class ProviderReplyGate: @unchecked Sendable {
    private let lock = NSLock()
    private var result: Result<Data, any Error>?
    private var continuation: CheckedContinuation<Data, any Error>?

    func install(_ continuation: CheckedContinuation<Data, any Error>) {
        let previous = lock.withLock { () -> Result<Data, any Error>? in
            if let result { return result }
            self.continuation = continuation
            return nil as Result<Data, any Error>?
        }
        if let previous { continuation.resume(with: previous) }
    }

    func finish(_ result: Result<Data, any Error>) {
        let previous = lock.withLock {
            guard self.result == nil else { return nil as CheckedContinuation<Data, any Error>? }
            self.result = result
            let previous = continuation
            continuation = nil
            return previous
        }
        previous?.resume(with: result)
    }
}
