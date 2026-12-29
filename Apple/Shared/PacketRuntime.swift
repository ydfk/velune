import Foundation

enum PacketRuntimeError: Error, LocalizedError {
    case invalidConfiguration
    case alreadyRunning
    case stopped
    case portInUse(Int)
    case bridge(Int32)

    var errorDescription: String? {
        switch self {
        case .invalidConfiguration: return "配置无效或包含当前尚不支持的资源。"
        case .alreadyRunning: return "已有运行中的内核会话。"
        case .stopped: return "内核会话已停止。"
        case .portInUse(let port): return "端口 \(port) 已被其他程序占用，请在设置中更换端口。"
        case .bridge: return "内核数据包处理失败。"
        }
    }
}

private final class StartupObserver {
    let receive: (TunnelStartupTrace.Stage) -> Void
    let receiveTrace: (String) -> Void
    init(_ receive: @escaping (TunnelStartupTrace.Stage) -> Void, trace: @escaping (String) -> Void = { _ in }) {
        self.receive = receive
        self.receiveTrace = trace
    }

    func update(_ value: Int32) {
        switch value {
        case 1: receive(.parsing)
        case 2: receive(.stack)
        case 3: receive(.applying)
        case 4: receive(.startingStack)
        default: break
        }
    }

    func trace(_ message: String) {
        receiveTrace(message)
    }
}

struct RuntimeMemorySnapshot: Sendable {
    let heapAllocBytes: UInt64
    let heapInuseBytes: UInt64
    let heapUnreleasedBytes: UInt64
    let goroutines: Int32
    let activeConnections: Int32
}

// 句柄只由 Go 注册表管理；接口可跨线程调用，停止时在 Go 中唤醒等待者。
final class PacketRuntime: RuntimeCoreControlling, @unchecked Sendable {
    private let handle: UInt64

    private let ownedDirectory: URL?
    let proxyPort: Int

    init(configuration: Data, directory: URL, outboundInterface: String,
         resources: [SnapshotResource] = [], resourceLocations: [SnapshotResourceLocation] = [],
         localProxy: Bool = false, requestedProxyPort: Int = 0, allowLAN: Bool = false,
         progress: @escaping (TunnelStartupTrace.Stage) -> Void = { _ in },
         trace: @escaping (String) -> Void = { _ in }) throws {
        guard !configuration.isEmpty, configuration.count <= SnapshotReader.maximumSize else { throw PacketRuntimeError.invalidConfiguration }
        let required = RuntimeResourceStager.requiredFilenames(in: configuration)
        let memoryGeo = resources.contains { required.contains($0.filename) }
        let locatedGeo = resourceLocations.contains { required.contains($0.filename) }
        guard !memoryGeo || !locatedGeo else { throw PacketRuntimeError.invalidConfiguration }
        let owned = memoryGeo || locatedGeo ? directory.appendingPathComponent("geo-runtime-" + UUID().uuidString) : nil
        let workspace = owned ?? directory
        do {
            if memoryGeo { try RuntimeResourceStager.stage(resources, in: workspace, allowedFilenames: required) }
            if locatedGeo { try RuntimeResourceStager.stage(resourceLocations, in: workspace, allowedFilenames: required) }
            if memoryGeo || locatedGeo { trace("stage_copy_done") }
            // Go 只在本次同步调用期间使用回调，不跨越句柄生命周期。
            let observer = Unmanaged.passRetained(StartupObserver(progress, trace: trace))
            defer { observer.release() }
            var identifier: UInt64 = 0
            var port: Int32 = 0
            let code = configuration.withUnsafeBytes { bytes in
                workspace.path.withCString { path in
                    #if os(macOS)
                    if localProxy {
                        return VeluneLocalProxyStartWithOptions(bytes.baseAddress!.assumingMemoryBound(to: CChar.self),
                                                                Int32(bytes.count), path, Int32(requestedProxyPort), allowLAN ? 1 : 0, &identifier, &port)
                    }
                    #endif
                    return outboundInterface.withCString { interface in
                        VeluneRuntimeStartTraced(bytes.baseAddress!.assumingMemoryBound(to: CChar.self),
                            Int32(bytes.count), path, interface, &identifier, { pointer, step in
                                guard let pointer else { return }
                                Unmanaged<StartupObserver>.fromOpaque(pointer).takeUnretainedValue().update(step)
                            }, { pointer, message in
                                guard let pointer, let message else { return }
                                Unmanaged<StartupObserver>.fromOpaque(pointer).takeUnretainedValue().trace(String(cString: message))
                            }, observer.toOpaque())
                    }
                }
            }
            guard code == 0 else {
                if code == 3 { throw PacketRuntimeError.alreadyRunning }
                if code == 9 { throw PacketRuntimeError.portInUse(requestedProxyPort) }
                throw PacketRuntimeError.invalidConfiguration
            }
            handle = identifier
            proxyPort = Int(port)
            ownedDirectory = owned
        } catch {
            if let owned { try? FileManager.default.removeItem(at: owned) }
            if let runtime = error as? PacketRuntimeError { throw runtime }
            throw PacketRuntimeError.invalidConfiguration
        }
    }

    @discardableResult
    func push(_ packet: Data) throws -> Bool {
        guard !packet.isEmpty, packet.count <= 1500 else { return false }
        let code = packet.withUnsafeBytes {
            VeluneRuntimePush(handle, $0.baseAddress!.assumingMemoryBound(to: CChar.self), Int32($0.count))
        }
        // 单包无效（code == 1）或队列已满（code == 4）时仅丢弃该包，避免畸形包或瞬时高峰终止整个隧道。
        if code == 1 || code == 4 { return false }
        if code == 2 || code == 6 { throw PacketRuntimeError.stopped }
        guard code == 0 else { throw PacketRuntimeError.bridge(code) }
        return true
    }

    // 必须在工作线程调用。超时只表示暂时没有数据，不代表连接失败。
    func pull() throws -> Data? {
        var bytes = [CChar](repeating: 0, count: 1500)
        return try pull(into: &bytes)
    }

    // 复用调用方预分配缓冲，消除后台持续流量时的反复内存分配。
    func pull(into buffer: inout [CChar]) throws -> Data? {
        let capacity = Int32(buffer.count)
        let result = VeluneRuntimePull(handle, &buffer, capacity, 1000)
        if result == -5 { return nil }
        if result == -2 || result == -6 { throw PacketRuntimeError.stopped }
        guard result > 0 else { throw PacketRuntimeError.bridge(result) }
        return Data(bytes: buffer, count: Int(result))
    }

    // 批量拉取回包写入调用方复用缓冲，降低后台高频数据包的跨语言与系统调用开销。
    func pullBatch(into buffer: inout [CChar], lengths: inout [Int32], maxPackets: Int = 32) throws -> Int {
        let count = min(maxPackets, lengths.count)
        guard count > 0, buffer.count >= 1500 else { return 0 }
        let capacity = Int32(buffer.count)
        let result = buffer.withUnsafeMutableBufferPointer { dst in
            lengths.withUnsafeMutableBufferPointer { lens in
                VeluneRuntimePullBatch(handle, dst.baseAddress, capacity, lens.baseAddress, Int32(count), 1000)
            }
        }
        if result == -5 { return 0 }
        if result == -2 || result == -6 { throw PacketRuntimeError.stopped }
        guard result > 0 else { throw PacketRuntimeError.bridge(result) }
        return Int(result)
    }

    func updateOutboundInterface(_ interface: String) {
        guard !interface.isEmpty else { return }
        interface.withCString { _ = VeluneRuntimeSetInterface(handle, $0) }
    }

    func setSuspended(_ suspended: Bool) {
        _ = VeluneRuntimeSetSuspended(handle, suspended ? 1 : 0)
    }

    var dnsReady: Bool { VeluneRuntimeDNSReady(handle) == 1 }

    var ipv6Enabled: Bool { VeluneRuntimeIPv6Enabled(handle) == 1 }

    /// 读取脱敏的网络诊断计数（如 tcpW/udpW/dnsW/rej/to/rst/nr/tls/res/dd/ud/td/od/st），全部为零时返回 nil。
    func networkDiagnosticSummary() -> String? {
        var buffer = [CChar](repeating: 0, count: 128)
        let capacity = Int32(buffer.count)
        let length = VeluneRuntimeNetworkDiag(handle, &buffer, capacity)
        guard length > 0 else { return nil }
        return buffer.withUnsafeBufferPointer { ptr in
            guard let base = ptr.baseAddress else { return nil }
            let raw = Data(bytes: base, count: min(Int(length), buffer.count - 1))
            let text = String(decoding: raw, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            return text.isEmpty ? nil : text
        }
    }

    /// 采样当前 Go 协程栈顶业务函数短名与计数（完全脱敏，用于定位协程暴涨源头）。
    func goroutineSummary() -> String? {
        var buffer = [CChar](repeating: 0, count: 160)
        let capacity = Int32(buffer.count)
        let length = VeluneRuntimeGoroutineSummary(handle, &buffer, capacity)
        guard length > 0 else { return nil }
        return buffer.withUnsafeBufferPointer { ptr in
            guard let base = ptr.baseAddress else { return nil }
            let raw = Data(bytes: base, count: min(Int(length), buffer.count - 1))
            let text = String(decoding: raw, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            return text.isEmpty ? nil : text
        }
    }

    func memoryStats() -> RuntimeMemorySnapshot? {
        var alloc: UInt64 = 0
        var inuse: UInt64 = 0
        var unreleased: UInt64 = 0
        var goroutines: Int32 = 0
        var connections: Int32 = 0
        guard VeluneRuntimeMemoryStats(handle, &alloc, &inuse, &unreleased, &goroutines, &connections) == 0 else {
            return nil
        }
        return RuntimeMemorySnapshot(
            heapAllocBytes: alloc,
            heapInuseBytes: inuse,
            heapUnreleasedBytes: unreleased,
            goroutines: goroutines,
            activeConnections: connections
        )
    }

    func stop() {
        _ = VeluneRuntimeStop(handle)
        if let ownedDirectory { try? FileManager.default.removeItem(at: ownedDirectory) }
    }

    deinit { stop() }
}

extension PacketRuntime {
    func control(_ request: CoreControlRequest) throws -> CoreControlReply {
        let encoded = try CoreControlCodec.encode(request)
        var output = Data(repeating: 0, count: CoreControlCodec.maximumBytes)
        let capacity = Int32(output.count)
        let result = output.withUnsafeMutableBytes { target in
            encoded.withUnsafeBytes { source in
                VeluneRuntimeCommand(handle, source.baseAddress!.assumingMemoryBound(to: CChar.self),
                                     Int32(source.count), target.baseAddress!.assumingMemoryBound(to: CChar.self), capacity)
            }
        }
        guard result > 0 else { throw PacketRuntimeError.bridge(result) }
        return try CoreControlCodec.reply(from: Data(output.prefix(Int(result))), matching: request)
    }
}
