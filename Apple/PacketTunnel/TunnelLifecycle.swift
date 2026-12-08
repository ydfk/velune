import Foundation

// 锁只保护状态，不跨越异步系统 API；取消中的启动完成清理前拒绝新启动。
final class TunnelLifecycle: @unchecked Sendable {
    private let lock = NSLock()
    private var token: UUID?
    private var starting = false
    private var stopping = false
    private var runtime: PacketRuntime?
    private var pump: PacketPump?

    func begin() throws -> UUID {
        try lock.withLock {
            guard !starting, !stopping, runtime == nil else { throw PacketRuntimeError.alreadyRunning }
            let created = UUID()
            token = created
            starting = true
            return created
        }
    }

    func register(_ runtime: PacketRuntime, token expected: UUID) -> Bool {
        lock.withLock {
            guard token == expected else { return false }
            self.runtime = runtime
            return true
        }
    }

    func activate(_ pump: PacketPump, token expected: UUID) -> Bool {
        lock.withLock {
            guard token == expected else { return false }
            self.pump = pump
            starting = false
            return true
        }
    }

    func finishFailedStart(token expected: UUID) {
        lock.withLock {
            if token == expected { token = nil; runtime = nil; pump = nil }
            starting = false
        }
    }

    func beginStop() {
        let previous = lock.withLock {
            stopping = true
            let result = (runtime, pump)
            token = nil
            runtime = nil
            pump = nil
            return result
        }
        previous.1?.stop()
        previous.0?.stop()
    }

    func finishStop() { lock.withLock { stopping = false } }
}
