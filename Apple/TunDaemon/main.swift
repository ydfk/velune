import CryptoKit
import Darwin
import Foundation

/// 特权后台守护进程（SMAppService.daemon）：以 root 权限直接驱动 Mihomo 原生 sing_tun (utun)。
/// 仅接受同一团队签名的宿主 `dev.velune` XPC 连接；不接收任意文件路径或命令行参数。
private final class TunSessionState: @unchecked Sendable {
    private let lock = NSLock()
    private let runtimeRoot: URL
    private var ownerID: UUID?
    private var activeHandle: UInt64 = 0
    private var activeDirectory: URL?
    private var activeDeviceName: String?
    private var activeBoundPort: Int?
    private var activeTunEnabled = false

    init() {
        let base = URL(fileURLWithPath: "/Library/Application Support/dev.velune.tun/runtime", isDirectory: true)
        runtimeRoot = base
        prepareRootAndCleanupStaleSessions()
    }

    private func prepareRootAndCleanupStaleSessions() {
        let fm = FileManager.default
        try? fm.createDirectory(at: runtimeRoot, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        guard let entries = try? fm.contentsOfDirectory(at: runtimeRoot, includingPropertiesForKeys: nil) else { return }
        for entry in entries where entry.lastPathComponent.hasPrefix("session-") {
            try? fm.removeItem(at: entry)
        }
    }

    func inspect() -> TunDaemonInspection {
        lock.withLock {
            TunDaemonInspection(
                running: activeHandle != 0,
                isRoot: geteuid() == 0,
                deviceName: activeDeviceName,
                boundPort: activeBoundPort,
                protocolVersion: 2,
                tunActive: activeHandle != 0 && activeTunEnabled
            )
        }
    }

    func start(
        owner: UUID,
        yaml: Data,
        metadata: [TunResourceTransfer],
        handles: [FileHandle],
        optionsData: Data
    ) -> TunOperationReply {
        guard geteuid() == 0 else {
            return TunOperationReply(result: .permissionDenied, stage: "euidCheck", detail: "uid=\(geteuid())")
        }
        guard !yaml.isEmpty, yaml.count <= 64 * 1024 * 1024 else {
            return TunOperationReply(result: .invalidConfiguration, stage: "yamlSize")
        }
        guard metadata.count == handles.count else {
            return TunOperationReply(result: .resourceValidationFailed, stage: "resourceCountMismatch")
        }

        let alreadyOwned = lock.withLock { () -> Bool in
            if ownerID != nil && ownerID != owner { return true }
            if activeHandle != 0 { return true }
            ownerID = owner
            return false
        }
        if alreadyOwned {
            let isBusy = lock.withLock { ownerID != owner }
            return TunOperationReply(result: isBusy ? .ownerBusy : .alreadyRunning, stage: "ownerCheck")
        }

        let sessionDir = runtimeRoot.appendingPathComponent("session-\(UUID().uuidString)", isDirectory: true)
        let resourceDir = sessionDir.appendingPathComponent("resources", isDirectory: true)
        let fm = FileManager.default
        var committed = false
        defer {
            if !committed {
                try? fm.removeItem(at: sessionDir)
                lock.withLock {
                    if ownerID == owner && activeHandle == 0 {
                        ownerID = nil
                    }
                }
            }
        }

        do {
            try fm.createDirectory(at: resourceDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            var totalBytes = 0
            for (meta, handle) in zip(metadata, handles) {
                guard TunIPC.isSafeResourceFilename(meta.filename),
                      meta.byteCount >= 0,
                      meta.byteCount <= TunIPC.maxSingleResourceBytes,
                      totalBytes <= TunIPC.maxTotalResourceBytes - meta.byteCount else {
                    return TunOperationReply(result: .resourceValidationFailed, stage: "resourceMeta")
                }
                let destination = resourceDir.appendingPathComponent(meta.filename)
                let writtenDigest = try copyAndHash(handle: handle, to: destination, expectedBytes: meta.byteCount)
                guard writtenDigest == meta.digest.lowercased() else {
                    return TunOperationReply(result: .resourceValidationFailed, stage: "resourceDigest")
                }
                totalBytes += meta.byteCount
            }
        } catch {
            return TunOperationReply(result: .resourceValidationFailed, stage: "resourceStage", detail: sanitize(error.localizedDescription))
        }

        var handleOut: UInt64 = 0
        var portOut: Int32 = 0
        var deviceBuffer = [CChar](repeating: 0, count: 64)
        var errorBuffer = [CChar](repeating: 0, count: 256)
        let deviceCap = Int32(deviceBuffer.count)
        let errorCap = Int32(errorBuffer.count)

        let status: Int32 = yaml.withUnsafeBytes { yamlBytes in
            sessionDir.path.withCString { dirPtr in
                let callNative: (UnsafePointer<CChar>?, Int32) -> Int32 = { optsPtr, optsLen in
                    VeluneNativeTunStart(
                        yamlBytes.baseAddress?.assumingMemoryBound(to: CChar.self),
                        Int32(yamlBytes.count),
                        dirPtr,
                        optsPtr,
                        optsLen,
                        &handleOut,
                        &deviceBuffer,
                        deviceCap,
                        &portOut,
                        &errorBuffer,
                        errorCap
                    )
                }
                if optionsData.isEmpty {
                    return callNative(nil, 0)
                }
                return optionsData.withUnsafeBytes { optsBytes in
                    callNative(optsBytes.baseAddress?.assumingMemoryBound(to: CChar.self), Int32(optsBytes.count))
                }
            }
        }

        guard status == 0, handleOut != 0 else {
            let errText = cString(from: errorBuffer)
            let mapped: TunDaemonResult
            switch status {
            case 3: mapped = .alreadyRunning
            case 10: mapped = .permissionDenied
            case 12: mapped = .unsupported
            case 1: mapped = .invalidConfiguration
            default: mapped = .startFailed
            }
            return TunOperationReply(result: mapped, stage: "nativeTunStart", detail: errText.isEmpty ? "code=\(status)" : sanitize(errText))
        }

        let requestedOptions = optionsData.isEmpty ? TunStartOptions() : ((try? JSONDecoder().decode(TunStartOptions.self, from: optionsData)) ?? TunStartOptions())
        let deviceName = cString(from: deviceBuffer)
        let resolvedDevice: String? = requestedOptions.tunEnabled ? (deviceName.isEmpty ? "utun" : deviceName) : nil
        let resolvedPort = portOut > 0 ? Int(portOut) : nil

        lock.withLock {
            activeHandle = handleOut
            activeDirectory = sessionDir
            activeDeviceName = resolvedDevice
            activeBoundPort = resolvedPort
            activeTunEnabled = requestedOptions.tunEnabled
        }
        committed = true
        return TunOperationReply(result: .ok, stage: "ready", deviceName: resolvedDevice, boundPort: resolvedPort)
    }

    func setTunEnabled(owner: UUID, enabled: Bool, optionsData: Data) -> TunOperationReply {
        let handle = lock.withLock { () -> UInt64 in
            guard ownerID == owner else { return 0 }
            return activeHandle
        }
        guard handle != 0 else {
            return TunOperationReply(result: .notRunning, stage: "notRunning")
        }
        var portOut: Int32 = 0
        var deviceBuffer = [CChar](repeating: 0, count: 64)
        var errorBuffer = [CChar](repeating: 0, count: 256)
        let deviceCap = Int32(deviceBuffer.count)
        let errorCap = Int32(errorBuffer.count)

        let status: Int32
        if optionsData.isEmpty {
            status = VeluneNativeTunSetEnabled(handle, enabled ? 1 : 0, nil, 0, &deviceBuffer, deviceCap, &portOut, &errorBuffer, errorCap)
        } else {
            status = optionsData.withUnsafeBytes { optsBytes in
                VeluneNativeTunSetEnabled(
                    handle,
                    enabled ? 1 : 0,
                    optsBytes.baseAddress?.assumingMemoryBound(to: CChar.self),
                    Int32(optsBytes.count),
                    &deviceBuffer,
                    deviceCap,
                    &portOut,
                    &errorBuffer,
                    errorCap
                )
            }
        }
        guard status == 0 else {
            let errText = cString(from: errorBuffer)
            let mapped: TunDaemonResult
            switch status {
            case 2: mapped = .notRunning
            case 10: mapped = .permissionDenied
            case 12: mapped = .unsupported
            case 1: mapped = .invalidConfiguration
            default: mapped = .startFailed
            }
            return TunOperationReply(result: mapped, stage: "setTunEnabled", detail: errText.isEmpty ? "code=\(status)" : sanitize(errText))
        }
        let deviceName = cString(from: deviceBuffer)
        let resolvedDevice: String? = enabled ? (deviceName.isEmpty ? "utun" : deviceName) : nil
        let resolvedPort = portOut > 0 ? Int(portOut) : nil
        lock.withLock {
            if activeHandle == handle {
                activeTunEnabled = enabled
                activeDeviceName = resolvedDevice
                if let resolvedPort {
                    activeBoundPort = resolvedPort
                }
            }
        }
        return TunOperationReply(result: .ok, stage: enabled ? "tunEnabled" : "tunDisabled", deviceName: resolvedDevice, boundPort: resolvedPort)
    }

    func executeControl(owner: UUID, requestData: Data) -> Data? {
        guard !requestData.isEmpty, requestData.count <= TunIPC.maxControlReplyBytes else {
            return Data("{\"error\":\"invalidRequest\"}".utf8)
        }
        let handle = lock.withLock { () -> UInt64 in
            guard ownerID == owner else { return 0 }
            return activeHandle
        }
        guard handle != 0 else {
            return Data("{\"error\":\"notRunning\"}".utf8)
        }
        var output = Data(repeating: 0, count: TunIPC.maxControlReplyBytes)
        let capacity = Int32(output.count)
        let length = output.withUnsafeMutableBytes { dst in
            requestData.withUnsafeBytes { src in
                VeluneRuntimeCommand(
                    handle,
                    src.baseAddress?.assumingMemoryBound(to: CChar.self),
                    Int32(src.count),
                    dst.baseAddress?.assumingMemoryBound(to: CChar.self),
                    capacity
                )
            }
        }
        guard length > 0 else {
            return Data("{\"error\":\"operationFailed\"}".utf8)
        }
        return Data(output.prefix(Int(length)))
    }

    func refreshNetwork() {
        let handle = lock.withLock { activeHandle }
        guard handle != 0 else { return }
        // 参数 0 触发 Go 层 tunnel.OnRunning / iface.FlushCache / resolver.ResetConnection，不覆写 AutoDetectInterface。
        _ = VeluneRuntimeSetSuspended(handle, 0)
    }

    func stop(owner: UUID?) -> (reply: TunOperationReply, needsRestart: Bool) {
        let (handle, directory, allowed) = lock.withLock { () -> (UInt64, URL?, Bool) in
            if let owner, let current = ownerID, current != owner {
                return (0, nil, false)
            }
            let h = activeHandle
            let dir = activeDirectory
            activeHandle = 0
            activeDirectory = nil
            activeDeviceName = nil
            activeBoundPort = nil
            activeTunEnabled = false
            ownerID = nil
            return (h, dir, true)
        }
        guard allowed else {
            return (TunOperationReply(result: .ownerBusy, stage: "ownerMismatch"), false)
        }
        var stopStatus: Int32 = 0
        if handle != 0 {
            stopStatus = VeluneRuntimeStop(handle)
        }
        if let directory {
            try? FileManager.default.removeItem(at: directory)
        }
        // Go 层返回 5（context.DeadlineExceeded）代表排空超时，需主动退出让 launchd 拉起干净实例。
        return (TunOperationReply(result: .ok, stage: "stopped"), stopStatus == 5)
    }

    private func copyAndHash(handle: FileHandle, to destination: URL, expectedBytes: Int) throws -> String {
        FileManager.default.createFile(atPath: destination.path, contents: nil, attributes: [.posixPermissions: 0o600])
        let writer = try FileHandle(forWritingTo: destination)
        defer {
            try? writer.close()
            try? handle.close()
        }
        var hasher = SHA256()
        var remaining = expectedBytes
        while remaining > 0 {
            let chunkLimit = min(remaining, 65536)
            guard let chunk = try handle.read(upToCount: chunkLimit), !chunk.isEmpty else {
                throw TunDaemonResult.resourceValidationFailed
            }
            hasher.update(data: chunk)
            try writer.write(contentsOf: chunk)
            remaining -= chunk.count
        }
        // 拒绝超出声明字节数的多余数据。
        if let extra = try handle.read(upToCount: 1), !extra.isEmpty {
            throw TunDaemonResult.resourceValidationFailed
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private func cString(from buffer: [CChar]) -> String {
        buffer.withUnsafeBufferPointer { ptr in
            guard let base = ptr.baseAddress else { return "" }
            return String(cString: base)
        }
    }

    private func sanitize(_ text: String) -> String {
        let singleLine = text.replacingOccurrences(of: "\n", with: " ").replacingOccurrences(of: "\r", with: " ")
        return String(singleLine.prefix(160))
    }
}

private final class TunDaemonDelegate: NSObject, NSXPCListenerDelegate, @unchecked Sendable {
    let state = TunSessionState()
    let lifecycleQueue = DispatchQueue(label: "dev.velune.tun.lifecycle")
    let controlQueue = DispatchQueue(label: "dev.velune.tun.control", attributes: .concurrent)
    // 仅在 lifecycleQueue 上读写，用于无连接且无活跃会话时自动退出以便升级后热加载新版二进制。
    private var activeConnections = 0
    private var idleExitWorkItem: DispatchWorkItem?

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        // 系统级 LaunchDaemon 运行在 uid 0，由 Mach 签名需求强制校验调用方必须为同团队签名的 dev.velune。
        lifecycleQueue.async { [weak self] in
            guard let self else { return }
            self.activeConnections += 1
            self.idleExitWorkItem?.cancel()
            self.idleExitWorkItem = nil
        }
        let client = TunDaemonClient(delegate: self)
        connection.exportedInterface = TunIPC.makeInterface()
        connection.exportedObject = client
        connection.invalidationHandler = { client.disconnected() }
        connection.resume()
        return true
    }

    func scheduleImmediateRestartExit() {
        idleExitWorkItem?.cancel()
        idleExitWorkItem = nil
        // 留出短暂窗口确保 XPC stop 回复先刷新回宿主，随后退出以便 launchd 重新拉起。
        lifecycleQueue.asyncAfter(deadline: .now() + 0.15) {
            _exit(0)
        }
    }

    func clientDisconnected(clientID: UUID) {
        lifecycleQueue.async { [weak self] in
            guard let self else { return }
            let outcome = self.state.stop(owner: clientID)
            self.activeConnections = max(0, self.activeConnections - 1)
            if outcome.needsRestart && self.activeConnections == 0 {
                _exit(0)
            }
            guard self.activeConnections == 0, !self.state.inspect().running else { return }
            self.idleExitWorkItem?.cancel()
            let workItem = DispatchWorkItem { [weak self] in
                guard let self else { return }
                if self.activeConnections == 0 && !self.state.inspect().running {
                    exit(0)
                }
            }
            self.idleExitWorkItem = workItem
            self.lifecycleQueue.asyncAfter(deadline: .now() + 1.5, execute: workItem)
        }
    }
}

private final class TunDaemonClient: NSObject, VeluneTunIPC, @unchecked Sendable {
    let delegate: TunDaemonDelegate
    let clientID = UUID()

    init(delegate: TunDaemonDelegate) {
        self.delegate = delegate
    }

    func inspect(_ reply: @escaping (Data?) -> Void) {
        let report = delegate.state.inspect()
        reply(try? JSONEncoder().encode(report))
    }

    func startWithYaml(_ yaml: Data, resourceMetadata: Data, resourceHandles: [FileHandle], optionsData: Data, reply: @escaping (Data?) -> Void) {
        delegate.lifecycleQueue.async { [delegate, clientID] in
            let metadata: [TunResourceTransfer]
            do {
                metadata = resourceMetadata.isEmpty ? [] : try JSONDecoder().decode([TunResourceTransfer].self, from: resourceMetadata)
            } catch {
                reply(try? JSONEncoder().encode(TunOperationReply(result: .resourceValidationFailed, stage: "decodeMetadata")))
                return
            }
            let result = delegate.state.start(
                owner: clientID,
                yaml: yaml,
                metadata: metadata,
                handles: resourceHandles,
                optionsData: optionsData
            )
            reply(try? JSONEncoder().encode(result))
        }
    }

    func setTunEnabled(_ enabled: Bool, optionsData: Data, reply: @escaping (Data?) -> Void) {
        delegate.lifecycleQueue.async { [delegate, clientID] in
            let result = delegate.state.setTunEnabled(owner: clientID, enabled: enabled, optionsData: optionsData)
            reply(try? JSONEncoder().encode(result))
        }
    }

    func control(_ requestData: Data, reply: @escaping (Data?) -> Void) {
        delegate.controlQueue.async { [delegate, clientID] in
            reply(delegate.state.executeControl(owner: clientID, requestData: requestData))
        }
    }

    func stop(_ reply: @escaping (Data?) -> Void) {
        delegate.lifecycleQueue.async { [delegate, clientID] in
            let outcome = delegate.state.stop(owner: clientID)
            reply(try? JSONEncoder().encode(outcome.reply))
            if outcome.needsRestart {
                delegate.scheduleImmediateRestartExit()
            }
        }
    }

    func disconnected() {
        delegate.clientDisconnected(clientID: clientID)
    }
}

private let daemonDelegate = TunDaemonDelegate()
private let networkMonitor = TunNetworkMonitor {
    DispatchQueue.global(qos: .utility).async {
        daemonDelegate.state.refreshNetwork()
    }
}
networkMonitor.start()
private let listener = NSXPCListener(machServiceName: TunIPC.name)
listener.setConnectionCodeSigningRequirement(ProxyIPC.requirement("dev.velune"))
listener.delegate = daemonDelegate
listener.resume()

/// 防止重复信号触发多次退出流程，同时满足 Swift 6 严格并发检查。
private final class ShutdownGuard: @unchecked Sendable {
    private let lock = NSLock()
    private var started = false

    func begin() -> Bool {
        lock.withLock {
            guard !started else { return false }
            started = true
            return true
        }
    }
}

private let shutdownGuard = ShutdownGuard()

// 优雅处理系统停止或终止信号，确保退出前尽量撤销 utun 与临时 DNS，并在 2.5s 内兜底退出以避免被 launchd SIGKILL。
signal(SIGTERM, SIG_IGN)
signal(SIGINT, SIG_IGN)
private let signalQueue = DispatchQueue(label: "dev.velune.tun.signals")
private let termSource = DispatchSource.makeSignalSource(signal: SIGTERM, queue: signalQueue)
private let intSource = DispatchSource.makeSignalSource(signal: SIGINT, queue: signalQueue)
private func shutdownAndExit() {
    guard shutdownGuard.begin() else { return }
    networkMonitor.stop()
    signalQueue.asyncAfter(deadline: .now() + 2.5) {
        _exit(0)
    }
    daemonDelegate.lifecycleQueue.async {
        _ = daemonDelegate.state.stop(owner: nil)
        _exit(0)
    }
}
termSource.setEventHandler(handler: shutdownAndExit)
intSource.setEventHandler(handler: shutdownAndExit)
termSource.resume()
intSource.resume()

dispatchMain()
