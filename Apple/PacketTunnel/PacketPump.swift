import Foundation
import NetworkExtension

// 生命周期由锁保护。readPackets 只有一个未完成请求，写入在独立串行队列批量写回。
final class PacketPump: @unchecked Sendable {
    private static let maxBatchPackets = 32
    private static let maxPacketSize = 1500

    private let flow: NEPacketTunnelFlow
    private let runtime: PacketRuntime
    private let onFailure: @Sendable (String) -> Void
    private let lock = NSLock()
    private var stopped = false
    private var pushDropCount: Int64 = 0
    private var writeFailureCount: Int64 = 0
    private let writer = DispatchQueue(label: "dev.velune.packet-writer", qos: .userInitiated)

    init(flow: NEPacketTunnelFlow, runtime: PacketRuntime, onFailure: @escaping @Sendable (String) -> Void) {
        self.flow = flow
        self.runtime = runtime
        self.onFailure = onFailure
    }

    private var isStopped: Bool { lock.withLock { stopped } }

    func stats() -> (pushDrops: Int64, writeFailures: Int64) {
        lock.withLock { (pushDropCount, writeFailureCount) }
    }

    func start() {
        readNext()
        writer.async { [weak self] in self?.writeLoop() }
    }

    /// 仅标记停止以立即中止 PacketFlow 读写，不触发内核同步排空。
    func markStopped() {
        lock.withLock { stopped = true }
    }

    func stop() {
        markStopped()
        runtime.stop()
    }

    private func fail(reason: String) {
        let shouldNotify = lock.withLock {
            guard !stopped else { return false }
            stopped = true
            return true
        }
        runtime.stop()
        if shouldNotify { onFailure(reason) }
    }

    private func readNext() {
        guard !isStopped else { return }
        flow.readPackets { [weak self] packets, _ in
            guard let self, !self.isStopped else { return }
            var shouldContinue = true
            var droppedInBatch: Int64 = 0
            autoreleasepool {
                for packet in packets {
                    do {
                        // 队列满或单包畸形时丢弃当前包，由传输层处理重传，不能终止整个隧道。
                        if try !self.runtime.push(packet) {
                            droppedInBatch += 1
                        }
                    } catch PacketRuntimeError.stopped {
                        shouldContinue = false
                        self.fail(reason: "read_stopped")
                        return
                    } catch {
                        droppedInBatch += 1
                        continue
                    }
                }
            }
            if droppedInBatch > 0 {
                self.lock.withLock { self.pushDropCount += droppedInBatch }
            }
            if shouldContinue {
                self.readNext()
            }
        }
    }

    private func writeLoop() {
        var buffer = [CChar](repeating: 0, count: Self.maxBatchPackets * Self.maxPacketSize)
        var lengths = [Int32](repeating: 0, count: Self.maxBatchPackets)
        var transientBackoffMs: UInt32 = 0
        while !isStopped {
            var failReason: String?
            var sleepMs: UInt32 = 0
            // 后台 GCD 线程不会自动排空 Autorelease Pool，必须按轮释放 ObjC 桥接临时对象以防触发 Jetsam。
            autoreleasepool {
                do {
                    let count = try runtime.pullBatch(into: &buffer, lengths: &lengths, maxPackets: Self.maxBatchPackets)
                    guard count > 0 else { return }
                    var packets: [Data] = []
                    var protocols: [NSNumber] = []
                    packets.reserveCapacity(count)
                    protocols.reserveCapacity(count)
                    buffer.withUnsafeBytes { raw in
                        guard let base = raw.baseAddress else { return }
                        var offset = 0
                        for index in 0..<count {
                            let length = Int(lengths[index])
                            guard length > 0, offset + length <= raw.count else { break }
                            let firstByte = raw[offset]
                            let packet = Data(bytes: base.advanced(by: offset), count: length)
                            packets.append(packet)
                            protocols.append(NSNumber(value: (firstByte >> 4) == 6 ? AF_INET6 : AF_INET))
                            offset += length
                        }
                    }
                    guard !packets.isEmpty else { return }
                    if flow.writePackets(packets, withProtocols: protocols) {
                        transientBackoffMs = 0
                    } else {
                        // 锁屏/切网瞬间写回失败属于正常瞬态，短暂退避后继续，绝不主动自杀拆隧道。
                        lock.withLock { writeFailureCount += 1 }
                        transientBackoffMs = min(max(transientBackoffMs + 10, 10), 50)
                        sleepMs = transientBackoffMs
                    }
                } catch PacketRuntimeError.stopped {
                    failReason = "write_stopped"
                } catch {
                    lock.withLock { writeFailureCount += 1 }
                    transientBackoffMs = min(max(transientBackoffMs + 10, 10), 50)
                    sleepMs = transientBackoffMs
                }
            }
            if let failReason {
                fail(reason: failReason)
                return
            }
            if sleepMs > 0 && !isStopped {
                usleep(sleepMs * 1000)
            }
        }
    }
}
