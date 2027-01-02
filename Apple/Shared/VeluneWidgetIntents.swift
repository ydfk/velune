#if os(iOS)
import AppIntents
import Foundation

/// 小组件与控制中心发起的隧道控制动作。
public enum VeluneWidgetTunnelAction: String, Sendable {
    case connect
    case disconnect
    case toggle
}

/// 进程内桥接器：确保前台 AppIntent 在主 App 完成初始化前也能安全等待并投递动作。
@MainActor
public final class VeluneWidgetIntentBridge {
    public static let shared = VeluneWidgetIntentBridge()

    private var handler: (@MainActor (VeluneWidgetTunnelAction) async -> Void)?
    private var waiter: (id: UUID, continuation: CheckedContinuation<Bool, Never>)?

    private init() {}

    public func register(_ handler: @escaping @MainActor (VeluneWidgetTunnelAction) async -> Void) {
        self.handler = handler
        if let currentWaiter = waiter {
            waiter = nil
            currentWaiter.continuation.resume(returning: true)
        }
    }

    public func dispatch(_ action: VeluneWidgetTunnelAction) async {
        if let handler {
            await handler(action)
            return
        }
        let waitID = UUID()
        let ready = await withCheckedContinuation { continuation in
            // 仅保留最新一次冷启动等待请求，避免前序请求长期挂起。
            if let previous = waiter {
                waiter = nil
                previous.continuation.resume(returning: false)
            }
            waiter = (id: waitID, continuation: continuation)
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(5))
                guard let self, self.waiter?.id == waitID else { return }
                let expired = self.waiter
                self.waiter = nil
                expired?.continuation.resume(returning: false)
            }
        }
        guard ready, let handler else { return }
        await handler(action)
    }
}

/// 打开微澜并连接当前配置。
struct ConnectVeluneIntent: AppIntent {
    static let title: LocalizedStringResource = "连接微澜"
    static let description = IntentDescription("打开微澜并连接当前代理配置。")
    static let supportedModes: IntentModes = .foreground

    func perform() async throws -> some IntentResult {
        await VeluneWidgetIntentBridge.shared.dispatch(.connect)
        return .result()
    }
}

/// 打开微澜并断开当前代理连接。
struct DisconnectVeluneIntent: AppIntent {
    static let title: LocalizedStringResource = "断开微澜"
    static let description = IntentDescription("打开微澜并断开当前代理连接。")
    static let supportedModes: IntentModes = .foreground

    func perform() async throws -> some IntentResult {
        await VeluneWidgetIntentBridge.shared.dispatch(.disconnect)
        return .result()
    }
}

/// 兼容控制中心与锁屏快捷按钮：打开微澜并切换代理连接状态。
struct OpenVeluneToggleIntent: AppIntent {
    static let title: LocalizedStringResource = "切换微澜连接"
    static let description = IntentDescription("打开微澜并切换代理连接状态。")
    static let supportedModes: IntentModes = .foreground

    func perform() async throws -> some IntentResult {
        await VeluneWidgetIntentBridge.shared.dispatch(.toggle)
        return .result()
    }
}
#endif
