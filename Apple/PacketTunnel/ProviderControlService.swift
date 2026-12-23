import Foundation

final class ProviderControlService: @unchecked Sendable {
    private let lifecycle: TunnelLifecycle
    private let lock = NSLock()
    private var inFlight = 0

    init(lifecycle: TunnelLifecycle) { self.lifecycle = lifecycle }

    func handle(_ content: Data, completion: ((Data?) -> Void)?) {
        let response = ProviderResponse(completion)
        guard let request = try? TunnelMessageCodec.request(from: content) else { response.finish(nil); return }
        if request.command == .status {
            response.finish(try? TunnelMessageCodec.encode(TunnelReply(requestID: request.id, report: lifecycle.report())))
            return
        }
        guard let runtime = lifecycle.controlRuntime(for: request), let command = request.control else {
            respond(request, failure: .staleSession, response: response)
            return
        }
        let accepted = lock.withLock {
            guard inFlight < 12 else { return false }
            inFlight += 1
            return true
        }
        guard accepted else { respond(request, failure: .busy, response: response); return }
        Task.detached { [self] in
            defer { lock.withLock { inFlight -= 1 } }
            let control: CoreControlReply
            do { control = try runtime.control(command) }
            catch let error as CoreControlFailure { control = CoreControlReply(error: error) }
            catch { control = CoreControlReply(error: .invalidRequest) }
            let report = lifecycle.report()
            guard report.isReady, report.sessionID == request.sessionID, report.identity == request.identity else {
                respond(request, failure: .staleSession, response: response)
                return
            }
            response.finish(try? TunnelMessageCodec.encode(TunnelReply(requestID: request.id, report: report, control: control)))
        }
    }

    private func respond(_ request: TunnelRequest, failure: TunnelReplyFailure, response: ProviderResponse) {
        response.finish(try? TunnelMessageCodec.encode(
            TunnelReply(requestID: request.id, report: lifecycle.report(), failure: failure)
        ))
    }
}

// 系统回调与工作任务的完成可能交错，响应只发送一次，不跨锁执行回调。
private final class ProviderResponse: @unchecked Sendable {
    private let lock = NSLock()
    private var completion: ((Data?) -> Void)?

    init(_ completion: ((Data?) -> Void)?) { self.completion = completion }

    func finish(_ content: Data?) {
        let previous = lock.withLock {
            let previous = completion
            completion = nil
            return previous
        }
        previous?(content)
    }
}
