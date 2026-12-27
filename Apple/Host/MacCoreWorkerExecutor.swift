#if os(macOS)
import Foundation

/// 通过内嵌无特权、无网络权限的 VeluneCoreWorker 子进程执行校验与编译。
/// 运行 Mac 系统代理时，宿主进程内已持有 activeRuntime；隔离进程可并发校验其他配置而不中断当前代理。
struct MacCoreWorkerExecutor: CoreOperationExecuting {
    private struct CompileEnvelope: Decodable {
        let status: Int32
        let yamlBase64: String?
        let reportBase64: String?
        let issueBase64: String?
        let diagnosticBase64: String?
    }

    private let workerURL: URL?
    private let fallback = InProcessCoreExecutor()

    init(workerURL: URL? = Bundle.main.executableURL?.deletingLastPathComponent().appendingPathComponent("VeluneCoreWorker")) {
        if let workerURL, FileManager.default.isExecutableFile(atPath: workerURL.path) {
            self.workerURL = workerURL
        } else {
            self.workerURL = nil
        }
    }

    func planResources(content: Data) async throws -> Data {
        guard let workerURL else { return try await fallback.planResources(content: content) }
        let (code, output) = try await run(workerURL, arguments: ["plan-resources"], input: content)
        guard code == 0 else { throw Self.mapExitCode(code) }
        return output
    }

    func planResourcesWithInputs(content: Data, workspace: URL) async throws -> Data {
        guard let workerURL else { return try await fallback.planResourcesWithInputs(content: content, workspace: workspace) }
        let (code, output) = try await run(workerURL, arguments: ["plan-resources-inputs", workspace.path], input: content)
        guard code == 0 else { throw Self.mapExitCode(code) }
        return output
    }

    func compileResources(content: Data, workspace: URL, target: RuntimeTarget, optionsJSON: Data? = nil) async throws -> (yaml: Data, report: AdaptationReport?) {
        guard let workerURL else { return try await fallback.compileResources(content: content, workspace: workspace, target: target, optionsJSON: optionsJSON) }
        var args = ["compile-resources", workspace.path, target.rawValue]
        if let optionsJSON, !optionsJSON.isEmpty {
            args.append(optionsJSON.base64EncodedString())
        }
        let (code, output) = try await run(workerURL, arguments: args, input: content)
        guard code == 0, let envelope = try? JSONDecoder().decode(CompileEnvelope.self, from: output) else {
            throw CoreProfileValidationError.invalidConfiguration
        }
        if envelope.status > 0, let yamlB64 = envelope.yamlBase64, let yaml = Data(base64Encoded: yamlB64) {
            let report = envelope.reportBase64
                .flatMap { Data(base64Encoded: $0) }
                .flatMap { try? JSONDecoder().decode(AdaptationReport.self, from: $0) }
            return (yaml, report)
        }
        switch envelope.status {
        case -3: throw CoreProfileValidationError.busy
        case -7:
            if let diagB64 = envelope.diagnosticBase64,
               let diagData = Data(base64Encoded: diagB64),
               let diag = try? JSONDecoder().decode(CoreResourceDiagnostic.self, from: diagData) {
                throw ResourcePreparationError.detailedLimitExceeded(diag.localizedMessage)
            }
            throw ResourcePreparationError.limitExceeded
        case -8: throw ResourcePreparationError.unsupported
        case -9:
            if let diagB64 = envelope.diagnosticBase64,
               let diagData = Data(base64Encoded: diagB64),
               let diag = try? JSONDecoder().decode(CoreResourceDiagnostic.self, from: diagData) {
                throw ResourcePreparationError.detailedInvalidResource(diag.localizedMessage)
            }
            throw ResourcePreparationError.invalidResource
        case -10: throw ResourcePreparationError.geodataRequired
        default:
            if let issueB64 = envelope.issueBase64,
               let issueData = Data(base64Encoded: issueB64),
               let issue = try? ConfigurationIssue.decode(issueData, source: content) {
                throw issue
            }
            throw CoreProfileValidationError.invalidConfiguration
        }
    }

    func buildNodeCatalog(yaml: Data, resources: [SnapshotResource], workspace: URL) async throws -> Data {
        guard let workerURL else { return try await fallback.buildNodeCatalog(yaml: yaml, resources: resources, workspace: workspace) }
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try RuntimeResourceStager.stage(resources, in: workspace, allowedFilenames: RuntimeResourceStager.requiredFilenames(in: yaml))
        let (code, output) = try await run(workerURL, arguments: ["build-catalog", workspace.path], input: yaml)
        if code == 7 { throw ResourcePreparationError.limitExceeded }
        if code == 3 { throw CoreProfileValidationError.busy }
        guard code == 0 else { throw ResourcePreparationError.invalidResource }
        return output
    }

    func explainFailure(content: Data) async -> ConfigurationIssue? {
        guard let workerURL else { return await fallback.explainFailure(content: content) }
        guard let (code, output) = try? await run(workerURL, arguments: ["explain-failure"], input: content),
              code == 0, !output.isEmpty else { return nil }
        return try? ConfigurationIssue.decode(output, source: content)
    }

    func convertNodeURIs(source: Data, workspace: URL) async throws -> Data {
        guard let workerURL else { return try await fallback.convertNodeURIs(source: source, workspace: workspace) }
        let (code, output) = try await run(workerURL, arguments: ["convert-uris", workspace.path], input: source)
        guard code == 0, !output.isEmpty else {
            throw NodeURIConversionError(code == 7 ? .exceedsLimit : .unavailable)
        }
        return output
    }

    private func run(_ executable: URL, arguments: [String], input: Data, timeoutSeconds: Double = 90) async throws -> (Int32, Data) {
        try Task.checkCancellation()
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        let stdinPipe = Pipe()
        let stdoutPipe = Pipe()
        process.standardInput = stdinPipe
        process.standardOutput = stdoutPipe
        process.standardError = FileHandle.nullDevice

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let gate = WorkerCompletionGate(continuation)
                let timeoutTask = Task {
                    do { try await Task.sleep(for: .seconds(timeoutSeconds)) }
                    catch { return }
                    if process.isRunning { process.terminate() }
                    gate.finish(.failure(CoreProfileValidationError.busy))
                }
                DispatchQueue.global(qos: .userInitiated).async {
                    do {
                        try process.run()
                        if !input.isEmpty {
                            try stdinPipe.fileHandleForWriting.write(contentsOf: input)
                        }
                        try? stdinPipe.fileHandleForWriting.close()
                        let data = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
                        process.waitUntilExit()
                        timeoutTask.cancel()
                        gate.finish(.success((process.terminationStatus, data)))
                    } catch {
                        timeoutTask.cancel()
                        gate.finish(.failure(CoreProfileValidationError.busy))
                    }
                }
            }
        } onCancel: {
            if process.isRunning { process.terminate() }
        }
    }

    private static func mapExitCode(_ code: Int32) -> any Error {
        switch code {
        case 3: return CoreProfileValidationError.busy
        case 7: return ResourcePreparationError.limitExceeded
        case 8: return ResourcePreparationError.unsupported
        case 9: return ResourcePreparationError.invalidResource
        case 10: return ResourcePreparationError.geodataRequired
        default: return CoreProfileValidationError.invalidConfiguration
        }
    }
}

private final class WorkerCompletionGate: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<(Int32, Data), any Error>?

    init(_ continuation: CheckedContinuation<(Int32, Data), any Error>) {
        self.continuation = continuation
    }

    func finish(_ result: Result<(Int32, Data), any Error>) {
        let target = lock.withLock {
            let current = continuation
            continuation = nil
            return current
        }
        target?.resume(with: result)
    }
}
#endif
