import Foundation
import IOKit
import IOKit.pwr_mgt
import Network

/// 监听 macOS 休眠/唤醒与物理网卡路径变更，在网络恢复或主物理接口切换后防抖通知守护进程刷新 DNS 连接池与接口缓存。
final class TunNetworkMonitor: @unchecked Sendable {
    // 对应 <IOKit/IOMessage.h> 中的 iokit_common_msg 常量（Swift 无法直接展开该 C 宏）。
    private static let messageCanSystemSleep: natural_t = 0xe000_0270
    private static let messageSystemWillSleep: natural_t = 0xe000_0280
    private static let messageSystemHasPoweredOn: natural_t = 0xe000_0300
    private static let debounceInterval: TimeInterval = 0.3

    private struct PathSnapshot: Equatable {
        let satisfied: Bool
        let primaryPhysicalInterface: String?
    }

    private let onRefresh: @Sendable () -> Void
    private let powerQueue = DispatchQueue(label: "dev.velune.tun.power")
    private let networkQueue = DispatchQueue(label: "dev.velune.tun.network")
    private let refreshQueue = DispatchQueue(label: "dev.velune.tun.network-refresh")
    private let stateLock = NSLock()

    private var started = false
    private var stopped = false
    private var pathMonitor: NWPathMonitor?
    private var lastSnapshot: PathSnapshot?
    private var pendingRefresh: DispatchWorkItem?

    private var rootPort: io_connect_t = IO_OBJECT_NULL
    private var notifyPort: IONotificationPortRef?
    private var notifier: io_object_t = IO_OBJECT_NULL
    private var retainedContext: UnsafeMutableRawPointer?

    init(onRefresh: @escaping @Sendable () -> Void) {
        self.onRefresh = onRefresh
    }

    func start() {
        let shouldStart = stateLock.withLock { () -> Bool in
            guard !started, !stopped else { return false }
            started = true
            return true
        }
        guard shouldStart else { return }

        startPathMonitor()
        startPowerMonitor()
    }

    func stop() {
        let (monitor, contextToRelease, shouldStopPower) = stateLock.withLock { () -> (NWPathMonitor?, UnsafeMutableRawPointer?, Bool) in
            guard !stopped else { return (nil, nil, false) }
            stopped = true
            let currentMonitor = pathMonitor
            pathMonitor = nil
            let context = retainedContext
            retainedContext = nil
            return (currentMonitor, context, notifyPort != nil || rootPort != IO_OBJECT_NULL || notifier != IO_OBJECT_NULL)
        }

        monitor?.cancel()

        refreshQueue.sync {
            pendingRefresh?.cancel()
            pendingRefresh = nil
        }

        if shouldStopPower {
            // 在 powerQueue 上同步反注册，确保不会再有在途电源回调访问已释放的上下文。
            powerQueue.sync {
                if notifier != IO_OBJECT_NULL {
                    var handle = notifier
                    IODeregisterForSystemPower(&handle)
                    notifier = IO_OBJECT_NULL
                }
                if let port = notifyPort {
                    IONotificationPortDestroy(port)
                    notifyPort = nil
                }
                if rootPort != IO_OBJECT_NULL {
                    IOServiceClose(rootPort)
                    rootPort = IO_OBJECT_NULL
                }
            }
        }

        if let contextToRelease {
            Unmanaged<TunNetworkMonitor>.fromOpaque(contextToRelease).release()
        }
    }

    private func startPathMonitor() {
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            self?.handlePathUpdate(path)
        }
        stateLock.withLock {
            pathMonitor = monitor
        }
        monitor.start(queue: networkQueue)
    }

    private func handlePathUpdate(_ path: NWPath) {
        // 忽略 .other（包含 utun 虚拟网卡）与 .loopback，仅追踪真实物理出口接口变化。
        let primaryInterface = path.availableInterfaces
            .first { $0.type != .other && $0.type != .loopback }?
            .name
        let snapshot = PathSnapshot(
            satisfied: path.status == .satisfied,
            primaryPhysicalInterface: primaryInterface
        )

        let shouldSchedule = stateLock.withLock { () -> Bool in
            defer { lastSnapshot = snapshot }
            guard let previous = lastSnapshot else {
                // 跳过首个启动快照，避免启动刚建立隧道时触发多余重置。
                return false
            }
            guard snapshot.satisfied else { return false }
            let recovered = !previous.satisfied
            let interfaceChanged = previous.primaryPhysicalInterface != snapshot.primaryPhysicalInterface
            return recovered || interfaceChanged
        }

        if shouldSchedule {
            scheduleRefresh()
        }
    }

    private func startPowerMonitor() {
        let context = Unmanaged.passRetained(self).toOpaque()
        var portRef: IONotificationPortRef?
        var notifierHandle: io_object_t = IO_OBJECT_NULL
        let port = IORegisterForSystemPower(
            context,
            &portRef,
            { refcon, _, messageType, messageArgument in
                guard let refcon else { return }
                let monitor = Unmanaged<TunNetworkMonitor>.fromOpaque(refcon).takeUnretainedValue()
                monitor.handlePowerMessage(type: messageType, argument: messageArgument)
            },
            &notifierHandle
        )

        guard port != IO_OBJECT_NULL, let validPortRef = portRef else {
            Unmanaged<TunNetworkMonitor>.fromOpaque(context).release()
            return
        }

        IONotificationPortSetDispatchQueue(validPortRef, powerQueue)
        stateLock.withLock {
            rootPort = port
            notifyPort = validPortRef
            notifier = notifierHandle
            retainedContext = context
        }
    }

    private func handlePowerMessage(type: natural_t, argument: UnsafeMutableRawPointer?) {
        switch type {
        case Self.messageCanSystemSleep, Self.messageSystemWillSleep:
            let port = stateLock.withLock { rootPort }
            if port != IO_OBJECT_NULL {
                IOAllowPowerChange(port, Int(bitPattern: argument))
            }
        case Self.messageSystemHasPoweredOn:
            scheduleRefresh()
        default:
            break
        }
    }

    private func scheduleRefresh() {
        refreshQueue.async { [weak self] in
            guard let self else { return }
            let isStopped = self.stateLock.withLock { self.stopped }
            guard !isStopped else { return }
            self.pendingRefresh?.cancel()
            let item = DispatchWorkItem { [weak self] in
                guard let self else { return }
                let stoppedNow = self.stateLock.withLock { self.stopped }
                guard !stoppedNow else { return }
                self.onRefresh()
            }
            self.pendingRefresh = item
            self.refreshQueue.asyncAfter(deadline: .now() + Self.debounceInterval, execute: item)
        }
    }
}
