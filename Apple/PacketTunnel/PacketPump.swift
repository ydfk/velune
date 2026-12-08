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
            do {
                for packet in packets {
                    // 队列满时丢弃当前包，由传输层处理重传，不能阻塞系统读取回调。
                    try self.runtime.push(packet)
                }
                self.readNext()
            } catch {
                self.fail()
            }
        }
    }

    private func writeLoop() {
        while !isStopped {
            do {
                guard let packet = try runtime.pull(), let first = packet.first else { continue }
                let family = first >> 4 == 6 ? AF_INET6 : AF_INET
                if !flow.writePackets([packet], withProtocols: [NSNumber(value: family)]) {
                    fail()
                }
            } catch {
                fail()
            }
        }
    }
}
