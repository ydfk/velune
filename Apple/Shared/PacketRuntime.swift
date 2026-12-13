import Foundation

enum PacketRuntimeError: Error, LocalizedError {
    case invalidConfiguration
    case alreadyRunning
    case stopped
    case bridge(Int32)

    var errorDescription: String? {
        switch self {
        case .invalidConfiguration: return "配置无效或包含当前尚不支持的资源。"
        case .alreadyRunning: return "已有运行中的内核会话。"
        case .stopped: return "内核会话已停止。"
        case .bridge: return "内核数据包处理失败。"
        }
    }
}

// 句柄只由 Go 注册表管理；接口可跨线程调用，停止时在 Go 中唤醒等待者。
final class PacketRuntime: RuntimeCoreControlling, @unchecked Sendable {
    private let handle: UInt64

    private let ownedDirectory: URL?

    init(configuration: Data, directory: URL, outboundInterface: String,
         resources: [SnapshotResource] = [], resourceLocations: [SnapshotResourceLocation] = []) throws {
        guard !configuration.isEmpty, configuration.count <= 4 * 1024 * 1024 else { throw PacketRuntimeError.invalidConfiguration }
        let memoryGeo = resources.contains { RuntimeResourceStager.geodataFilenames.contains($0.filename) }
        let locatedGeo = resourceLocations.contains { RuntimeResourceStager.geodataFilenames.contains($0.filename) }
        guard !memoryGeo || !locatedGeo else { throw PacketRuntimeError.invalidConfiguration }
        let owned = memoryGeo || locatedGeo ? directory.appendingPathComponent("geo-runtime-" + UUID().uuidString) : nil
        let workspace = owned ?? directory
        do {
            if memoryGeo { try RuntimeResourceStager.stage(resources, in: workspace) }
            if locatedGeo { try RuntimeResourceStager.stage(resourceLocations, in: workspace) }
            var identifier: UInt64 = 0
            let code = configuration.withUnsafeBytes { bytes in
                workspace.path.withCString { path in
                    outboundInterface.withCString { interface in
                        VeluneRuntimeStart(bytes.baseAddress!.assumingMemoryBound(to: CChar.self),
                                           Int32(bytes.count), path, interface, &identifier)
                    }
                }
            }
            guard code == 0 else {
                if code == 3 { throw PacketRuntimeError.alreadyRunning }
                throw PacketRuntimeError.invalidConfiguration
            }
            handle = identifier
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
        if code == 4 { return false }
        if code == 2 || code == 6 { throw PacketRuntimeError.stopped }
        guard code == 0 else { throw PacketRuntimeError.bridge(code) }
        return true
    }

    // 必须在工作线程调用。超时只表示暂时没有数据，不代表连接失败。
    func pull() throws -> Data? {
        var bytes = [CChar](repeating: 0, count: 1500)
        let result = VeluneRuntimePull(handle, &bytes, Int32(bytes.count), 250)
        if result == -5 { return nil }
        if result == -2 || result == -6 { throw PacketRuntimeError.stopped }
        guard result > 0 else { throw PacketRuntimeError.bridge(result) }
        return Data(bytes: bytes, count: Int(result))
    }

    var dnsReady: Bool { VeluneRuntimeDNSReady(handle) == 1 }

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
