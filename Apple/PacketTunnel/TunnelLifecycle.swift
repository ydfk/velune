import Darwin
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

    /// 原子拆离当前活跃会话句柄并置为 stopping，便于调用方先撤销系统网络配置再异步排空内核。
    func detachForStop() -> (pump: PacketPump?, routing: DeviceRoutingRuntime?) {
        lock.withLock {
            stopping = true
            healthy = false
            identity = nil
            let result = (pump, routing)
            token = nil
            runtime = nil
            routing = nil
            pump = nil
            return result
        }
    }

    func beginStop() {
        let detached = detachForStop()
        detached.pump?.stop()
        detached.routing?.stop()
    }

    func report() -> ProviderReport {
        let footprint = Self.currentMemoryFootprintBytes()
        return lock.withLock {
            let phase: ProviderPhase = stopping || (runtime != nil && !healthy && !starting) ? .stopping
                : starting ? .starting : runtime != nil && healthy ? .running : .stopped
            return ProviderReport(phase: phase, sessionID: token, identity: identity,
                                  restoration: routing?.restoration, memoryFootprintBytes: footprint)
        }
    }

    /// 通过公开 Mach task_info(TASK_VM_INFO) 读取扩展进程真实物理内存足迹（与 Jetsam 判定口径一致）。
    static func currentMemoryFootprintBytes() -> UInt64? {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { rebound in
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), rebound, &count)
            }
        }
        guard result == KERN_SUCCESS else { return nil }
        return UInt64(info.phys_footprint)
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
