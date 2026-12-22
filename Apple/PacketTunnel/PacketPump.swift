import Foundation
import NetworkExtension

// 生命周期由锁保护。readPackets 只有一个未完成请求，写入在独立串行队列。
final class PacketPump: @unchecked Sendable {
    private let flow: NEPacketTunnelFlow
    private let runtime: PacketRuntime
    private let onFailure: @Sendable () -> Void
    private let lock = NSLock()
    private var stopped = false
    private let writer = DispatchQueue(label: "dev.velune.packet-writer", qos: .userInitiated)

    init(flow: NEPacketTunnelFlow, runtime: PacketRuntime, onFailure: @escaping @Sendable () -> Void) {
        self.flow = flow
        self.runtime = runtime
        self.onFailure = onFailure
    }

    private var isStopped: Bool { lock.withLock { stopped } }

    func start() {
        readNext()
        writer.async { [weak self] in self?.writeLoop() }
    }

    func stop() {
        lock.withLock { stopped = true }
        runtime.stop()
    }

    private func fail() {
        let shouldNotify = lock.withLock {
            guard !stopped else { return false }
            stopped = true
            return true
        }
        runtime.stop()
        if shouldNotify { onFailure() }
    }

    private func readNext() {
        guard !isStopped else { return }
        flow.readPackets { [weak self] packets, _ in
            guard let self, !self.isStopped else { return }
            var shouldContinue = true
            autoreleasepool {
                for packet in packets {
                    do {
                        // 队列满或单包畸形时丢弃当前包，由传输层处理重传，不能终止整个隧道。
                        try self.runtime.push(packet)
                    } catch PacketRuntimeError.stopped {
                        shouldContinue = false
                        self.fail()
                        return
                    } catch {
                        continue
                    }
                }
            }
            if shouldContinue {
                self.readNext()
            }
        }
    }

    private func writeLoop() {
        var buffer = [CChar](repeating: 0, count: 1500)
        var consecutiveWriteFailures = 0
        while !isStopped {
            var shouldFail = false
            // 后台 GCD 线程不会自动排空 Autorelease Pool，必须按轮释放 ObjC 桥接临时对象以防触发 Jetsam。
            autoreleasepool {
                do {
                    guard let packet = try runtime.pull(into: &buffer), let first = packet.first else { return }
                    let family = first >> 4 == 6 ? AF_INET6 : AF_INET
                    if flow.writePackets([packet], withProtocols: [NSNumber(value: family)]) {
                        consecutiveWriteFailures = 0
                    } else {
                        consecutiveWriteFailures += 1
                        if consecutiveWriteFailures >= 500 {
                            shouldFail = true
                        }
                    }
                } catch PacketRuntimeError.stopped {
                    shouldFail = true
                } catch {
                    consecutiveWriteFailures += 1
                    if consecutiveWriteFailures >= 500 {
                        shouldFail = true
                    }
                }
            }
            if shouldFail {
                fail()
                return
            }
        }
    }
}
