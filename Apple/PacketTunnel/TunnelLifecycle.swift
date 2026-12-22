import Foundation

// 锁只保护状态，不跨越异步系统 API；取消中的启动完成清理前拒绝新启动。
final class TunnelLifecycle: @unchecked Sendable {
    private let lock = NSLock()
    private var token: UUID?
    private var starting = false
    private var stopping = false
    private var runtime: PacketRuntime?
    private var pump: PacketPump?
    private var routing: DeviceRoutingRuntime?
    private var identity: TunnelIdentity?
    private var healthy = false

    func begin() throws -> UUID {
        try lock.withLock {
            guard !starting, !stopping, runtime == nil else { throw PacketRuntimeError.alreadyRunning }
            let created = UUID()
            token = created
            starting = true
            return created
        }
    }

    func register(_ runtime: PacketRuntime, routing: DeviceRoutingRuntime, identity: TunnelIdentity, token expected: UUID) -> Bool {
        lock.withLock {
            guard token == expected else { return false }
            self.runtime = runtime
            self.routing = routing
            self.identity = identity
            return true
        }
    }

    func activate(_ pump: PacketPump, token expected: UUID) -> Bool {
        lock.withLock {
            guard token == expected else { return false }
            self.pump = pump
            starting = false
            healthy = true
            return true
        }
    }

    func finishFailedStart(token expected: UUID) {
        lock.withLock {
            if token == expected { token = nil; runtime = nil; routing = nil; pump = nil; identity = nil; healthy = false }
            starting = false
        }
    }

    func beginStop() {
        let previous = lock.withLock {
            stopping = true
            healthy = false
            identity = nil
            let result = (routing, pump)
            token = nil
            runtime = nil
            routing = nil
            pump = nil
            return result
        }
        previous.1?.stop()
        previous.0?.stop()
    }

    func report() -> ProviderReport {
        lock.withLock {
            let phase: ProviderPhase = stopping || (runtime != nil && !healthy && !starting) ? .stopping
                : starting ? .starting : runtime != nil && healthy ? .running : .stopped
            return ProviderReport(phase: phase, sessionID: token, identity: identity, restoration: routing?.restoration)
        }
    }

    func controlRuntime(for request: TunnelRequest) -> DeviceRoutingRuntime? {
        lock.withLock {
            guard !starting, !stopping, healthy, token == request.sessionID, identity == request.identity else { return nil }
            return routing
        }
    }

    func markUnhealthy() { lock.withLock { healthy = false } }

    func activeRuntime() -> PacketRuntime? {
        lock.withLock {
            guard !starting, !stopping, healthy else { return nil }
            return runtime
        }
    }

    func finishStop() { lock.withLock { stopping = false } }
}
