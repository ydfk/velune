import Foundation

// 重型缓存校验/C 读取串行执行；等待中的旧请求只保留任务闭包，不提前加载资源。
public actor PreparedRuleReadQueue {
    private var generation: UInt64 = 0
    private var running: Task<FrozenRuleReply, any Error>?
    public init() {}
    public func perform(_ operation: @escaping @Sendable () async throws -> FrozenRuleReply) async throws -> FrozenRuleReply {
        generation &+= 1; let ticket = generation
        let previous = running
        defer { if generation == ticket { running = nil } }
        // 新请求不取消别人的有效读取；取消由所属调用者传播，并等待实际工作排空。
        if let previous { _ = await previous.result }
        try Task.checkCancellation()
        guard generation == ticket else { throw CancellationError() }
        let task = Task { try await operation() }
        running = task
        let value = try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
        try Task.checkCancellation()
        return value
    }
}
