import Foundation
import Observation

@MainActor @Observable public final class NodeURIImportController {
    public var input = "" {
        didSet {
            // Swift 字符串规范等价不代表原始凭据字节相同。
            if !input.utf8.elementsEqual(oldValue.utf8) { invalidate() }
        }
    }
    public private(set) var snapshot: ConvertedNodeProfile?
    public private(set) var converting = false
    public private(set) var failure: String?
    @ObservationIgnored private let converter: any NodeURIConverting
    @ObservationIgnored private var generation: UInt64 = 0
    @ObservationIgnored private var work: Task<ConvertedNodeProfile, any Error>?

    public init(converter: any NodeURIConverting) { self.converter = converter }
    public func close() { input = ""; invalidate() }
    public func cancel() { invalidate(); failure = "转换已取消，输入仍保留。" }
    public func deactivate() { invalidate() }

    public func convert() async {
        invalidate()
        guard !input.isEmpty else { failure = NodeURIConversionError(.empty).message; return }
        // 在复制 UTF-8 数据前拒绝超限草稿。
        guard input.utf8.count <= ConvertedNodeProfile.maximumInputBytes else { failure = NodeURIConversionError(.exceedsLimit).message; return }
        let source = Data(input.utf8), ticket = generation
        converting = true
        let converter = converter
        let task = Task { try await converter.convert(source) }
        work = task
        defer { if ticket == generation { converting = false; work = nil } }
        do {
            let value = try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
            try Task.checkCancellation()
            guard ticket == generation else { return }
            try value.validate(source: source)
            snapshot = value
        } catch {
            guard ticket == generation else { return }
            if error is CancellationError { failure = "转换已取消，输入仍保留。" }
            else if let issue = error as? NodeURIConversionError { failure = issue.message }
            else { failure = NodeURIConversionError(.unavailable).message }
        }
    }
    private func invalidate() {
        generation &+= 1; work?.cancel(); work = nil
        snapshot = nil; converting = false; failure = nil
    }
}
