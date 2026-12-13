import Foundation
import Observation

@MainActor @Observable public final class QRCodeImportController {
    public private(set) var payloads: [QRCodePayload] = []
    public private(set) var reading = false
    public private(set) var failure: String?
    @ObservationIgnored private let reader: any QRCodeImageReading
    @ObservationIgnored private var operation: Task<[QRCodePayload], any Error>?
    @ObservationIgnored private var generation: UInt64 = 0

    public init(reader: any QRCodeImageReading = SystemQRCodeImageReader()) { self.reader = reader }
    public func close() {
        generation &+= 1; operation?.cancel(); operation = nil
        payloads = []; failure = nil; reading = false
    }
    public func read(_ url: URL) async {
        close(); reading = true
        let ticket = generation, reader = reader
        let task = Task {
            let bytes = try await LocalResourceFileReader.readCancellable(url, maximumBytes: SystemQRCodeImageReader.maximumBytes)
            return try await reader.payloads(in: bytes)
        }
        operation = task
        defer { if generation == ticket { operation = nil; reading = false } }
        do {
            let result = try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
            try Task.checkCancellation()
            guard generation == ticket else { return }
            guard !result.isEmpty, result.count <= SystemQRCodeImageReader.maximumCodes,
                  Set(result.map(\.id)).count == result.count else { throw QRCodeImageError.noCode }
            payloads = result
        } catch {
            guard generation == ticket else { return }
            if error is CancellationError { failure = "图片读取已取消，可以重新选择。" }
            else if let error = error as? QRCodeImageError { failure = error.message }
            else if case LocalResourceFileError.exceedsLimit = error { failure = QRCodeImageError.exceedsLimit.message }
            else { failure = "无法读取所选图片，请重新选择，或粘贴订阅地址。" }
        }
    }
}
