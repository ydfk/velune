import Foundation
import Observation

public enum SubscriptionLinkFailure: Error, Sendable {
    case changed, missing, unavailable, cancelled
    public var message: String {
        switch self {
        case .changed: "配置版本或来源已变化，请返回后重新打开订阅链接页面。"
        case .missing: "订阅已被删除，或这份配置没有订阅链接。"
        case .unavailable: "暂时无法读取订阅链接，请确认钥匙串可用后重试。"
        case .cancelled: "读取已取消，可以重新读取链接。"
        }
    }
}
@MainActor @Observable public final class SubscriptionLinkController {
    public private(set) var snapshot: SubscriptionLinkSnapshot?
    public private(set) var readAt: Date?
    public private(set) var loading = false
    public private(set) var failure: SubscriptionLinkFailure?
    public private(set) var qrCode: SubscriptionQRCode?
    public private(set) var qrGenerating = false
    public private(set) var qrFailure: String?
    @ObservationIgnored private var record: ProfileRecord?
    @ObservationIgnored private let provider: any SubscriptionLinkProviding
    @ObservationIgnored private var generation: UInt64 = 0
    @ObservationIgnored private var qrGeneration: UInt64 = 0
    @ObservationIgnored private var readTask: Task<SubscriptionLinkSnapshot, any Error>?
    @ObservationIgnored private var qrTask: Task<SubscriptionQRCode, any Error>?

    public init(provider: any SubscriptionLinkProviding) { self.provider = provider }
    public func bind(_ record: ProfileRecord?) async {
        close(); self.record = record
        guard record?.source == .subscription else { failure = .missing; return }
        await reload()
    }
    public func close() {
        generation &+= 1; readTask?.cancel(); qrTask?.cancel(); readTask = nil; qrTask = nil
        snapshot = nil; readAt = nil; failure = nil; loading = false
        hideQRCode()
    }
    public func hideQRCode() {
        qrGeneration &+= 1; qrTask?.cancel(); qrTask = nil; qrCode = nil; qrGenerating = false; qrFailure = nil
    }
    public func reload() async {
        guard let record, record.source == .subscription, !loading else { return }
        close()
        let ticket = generation, provider = provider
        loading = true
        let task = Task { try await provider.subscriptionLink(profileID: record.id, expectedRevisionID: record.revisionID) }
        readTask = task
        defer { if generation == ticket { readTask = nil; loading = false } }
        do {
            let value = try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
            try Task.checkCancellation()
            guard generation == ticket else { return }
            guard value.profileID == record.id, value.revisionID == record.revisionID else { throw ProfileLibraryError.revisionConflict }
            snapshot = value; readAt = Date()
        } catch {
            guard generation == ticket else { return }
            if error is CancellationError { failure = .cancelled }
            else if let error = error as? ProfileLibraryError {
                switch error {
                case .revisionConflict: failure = .changed
                case .notSubscription, .notFound: failure = .missing
                default: failure = .unavailable
                }
            } else { failure = .unavailable }
        }
    }
    public func showQRCode() async {
        guard let snapshot, !qrGenerating else { return }
        qrGeneration &+= 1
        let ticket = generation, qrTicket = qrGeneration
        qrGenerating = true; qrFailure = nil
        let task = Task.detached(priority: .userInitiated) { try SubscriptionQRCode.generate(snapshot) }
        qrTask = task
        defer { if generation == ticket, qrGeneration == qrTicket { qrTask = nil; qrGenerating = false } }
        do {
            let code = try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
            try Task.checkCancellation()
            guard generation == ticket, qrGeneration == qrTicket else { return }
            qrCode = code
        } catch {
            guard generation == ticket, qrGeneration == qrTicket else { return }
            if case SubscriptionQRCodeError.tooLong = error {
                qrFailure = "链接过长，无法生成二维码。请复制或分享完整链接。"
            } else if !(error is CancellationError) {
                qrFailure = "二维码暂时无法生成，请重试，或复制完整链接。"
            }
        }
    }
}
