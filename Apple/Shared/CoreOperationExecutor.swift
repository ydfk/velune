import Foundation

/// 抽象核心规划、编译、目录构建与失败解释调用，便于 macOS 宿主注入无特权隔离进程（避免与运行中本地代理互斥）。
protocol CoreOperationExecuting: Sendable {
    func planResources(content: Data) async throws -> Data
    func planResourcesWithInputs(content: Data, workspace: URL) async throws -> Data
    func compileResources(content: Data, workspace: URL, target: RuntimeTarget, optionsJSON: Data?) async throws -> (yaml: Data, report: AdaptationReport?)
    func buildNodeCatalog(yaml: Data, resources: [SnapshotResource], workspace: URL) async throws -> Data
    func explainFailure(content: Data) async -> ConfigurationIssue?
    func convertNodeURIs(source: Data, workspace: URL) async throws -> Data
}

extension CoreOperationExecuting {
    func compileResources(content: Data, workspace: URL, target: RuntimeTarget) async throws -> (yaml: Data, report: AdaptationReport?) {
        try await compileResources(content: content, workspace: workspace, target: target, optionsJSON: nil)
    }
}

struct InProcessCoreExecutor: CoreOperationExecuting {
    func planResources(content: Data) async throws -> Data {
        try await callCore(content: content, workspace: nil, planInputs: false, target: .appleTunnel).payload
    }

    func planResourcesWithInputs(content: Data, workspace: URL) async throws -> Data {
        try await callCore(content: content, workspace: workspace.path, planInputs: true, target: .appleTunnel).payload
    }

    func compileResources(content: Data, workspace: URL, target: RuntimeTarget, optionsJSON: Data? = nil) async throws -> (yaml: Data, report: AdaptationReport?) {
        let compiled = try await callCore(content: content, workspace: workspace.path, planInputs: false, target: target, optionsJSON: optionsJSON)
        let decoded = compiled.reportData.flatMap { try? JSONDecoder().decode(AdaptationReport.self, from: $0) }
        #if os(iOS)
        VeluneReleaseIdleMemory()
        #endif
        return (compiled.payload, decoded)
    }

    func buildNodeCatalog(yaml: Data, resources: [SnapshotResource], workspace: URL) async throws -> Data {
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try RuntimeResourceStager.stage(resources, in: workspace, allowedFilenames: RuntimeResourceStager.requiredFilenames(in: yaml))
        let encoded: (Int32, Data) = await Task.detached {
            var output = Data(repeating: 0, count: OfflineNodeCatalog.maximumBytes)
            let capacity = Int32(output.count)
            let status = output.withUnsafeMutableBytes { target in
                yaml.withUnsafeBytes { source in
                    workspace.path.withCString {
                        VeluneBuildNodeCatalog(source.baseAddress!.assumingMemoryBound(to: CChar.self), Int32(source.count),
                                               $0, target.baseAddress!.assumingMemoryBound(to: CChar.self), capacity)
                    }
                }
            }
            return (status, status > 0 ? Data(output.prefix(Int(status))) : Data())
        }.value
        if encoded.0 == -7 { throw ResourcePreparationError.limitExceeded }
        if encoded.0 == -3 { throw CoreProfileValidationError.busy }
        guard encoded.0 > 0 else { throw ResourcePreparationError.invalidResource }
        #if os(iOS)
        VeluneReleaseIdleMemory()
        #endif
        return encoded.1
    }

    func explainFailure(content: Data) async -> ConfigurationIssue? {
        await Task.detached {
            var output = Data(repeating: 0, count: 16 * 1024)
            let capacity = Int32(output.count)
            let length = output.withUnsafeMutableBytes { destination in
                content.withUnsafeBytes { source in
                    VeluneExplainConfigurationFailure(source.baseAddress!.assumingMemoryBound(to: CChar.self),
                        Int32(source.count), destination.baseAddress!.assumingMemoryBound(to: CChar.self), capacity)
                }
            }
            guard length > 0, length <= capacity else { return nil }
            return try? ConfigurationIssue.decode(Data(output.prefix(Int(length))), source: content)
        }.value
    }

    func convertNodeURIs(source: Data, workspace: URL) async throws -> Data {
        try await Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            var output = Data(repeating: 0, count: ConvertedNodeProfile.maximumResultBytes)
            let capacity = Int32(output.count)
            let length = output.withUnsafeMutableBytes { destination in
                source.withUnsafeBytes { input in
                    workspace.path.withCString {
                        VeluneConvertNodeURIs(input.baseAddress!.assumingMemoryBound(to: CChar.self), Int32(input.count), $0,
                                              destination.baseAddress!.assumingMemoryBound(to: CChar.self), capacity)
                    }
                }
            }
            try Task.checkCancellation()
            guard length > 0, length <= capacity else {
                throw NodeURIConversionError(length == -7 ? .exceedsLimit : .unavailable)
            }
            return Data(output.prefix(Int(length)))
        }.value
    }

    private func callCore(content: Data, workspace: String?, planInputs: Bool, target: RuntimeTarget, optionsJSON: Data? = nil) async throws -> (payload: Data, reportData: Data?) {
        let isPlan = workspace == nil || planInputs
        let bufferSizes: [Int] = isPlan
            ? [1024 * 1024, 4 * 1024 * 1024]
            : {
                var sizes = [4 * 1024 * 1024, 16 * 1024 * 1024, SnapshotReader.maximumSize]
                    .filter { $0 <= SnapshotReader.maximumSize }
                if sizes.isEmpty || sizes.last != SnapshotReader.maximumSize {
                    sizes.append(SnapshotReader.maximumSize)
                }
                return sizes
            }()

        let result: (Int32, Data, Data?, ConfigurationIssue?, CoreResourceDiagnostic?) = await Task.detached {
            var lastStatus: Int32 = -1
            var lastPayload = Data()
            var lastReportData: Data?
            for size in bufferSizes {
                var output = Data(repeating: 0, count: size)
                var reportBuffer = Data(repeating: 0, count: isPlan ? 0 : 64 * 1024)
                let capacity = Int32(output.count)
                let reportCapacity = Int32(reportBuffer.count)
                var reportLength: Int32 = 0
                let status = output.withUnsafeMutableBytes { destination in
                    content.withUnsafeBytes { input in
                        let source = input.baseAddress!.assumingMemoryBound(to: CChar.self)
                        let targetPtr = destination.baseAddress!.assumingMemoryBound(to: CChar.self)
                        if let workspace {
                            return workspace.withCString { path in
                                if planInputs {
                                    return VelunePlanResourcesWithInputs(source, Int32(input.count), path, targetPtr, capacity)
                                }
                                return target.rawValue.withCString { targetCString in
                                    reportBuffer.withUnsafeMutableBytes { reportDest in
                                        if let optionsJSON, !optionsJSON.isEmpty {
                                            return optionsJSON.withUnsafeBytes { optsPtr in
                                                VeluneCompileResourcesWithOptions(
                                                    source, Int32(input.count), path, targetCString,
                                                    optsPtr.baseAddress?.assumingMemoryBound(to: CChar.self), Int32(optionsJSON.count),
                                                    targetPtr, capacity,
                                                    reportDest.baseAddress?.assumingMemoryBound(to: CChar.self), reportCapacity, &reportLength
                                                )
                                            }
                                        }
                                        return VeluneCompileResourcesForTarget(
                                            source, Int32(input.count), path, targetCString,
                                            targetPtr, capacity,
                                            reportDest.baseAddress?.assumingMemoryBound(to: CChar.self), reportCapacity, &reportLength
                                        )
                                    }
                                }
                            }
                        }
                        return VelunePlanResources(source, Int32(input.count), targetPtr, capacity)
                    }
                }
                lastStatus = status
                if status == -11 {
                    // 输出缓冲区不足，自动按阶梯扩容重试，避免小配置预分配大块内存。
                    continue
                }
                lastPayload = status > 0 ? Data(output.prefix(Int(status))) : Data()
                lastReportData = (status > 0 && reportLength > 0 && reportLength <= reportCapacity)
                    ? Data(reportBuffer.prefix(Int(reportLength)))
                    : nil
                break
            }
            let issue = lastStatus == -1 ? Self.explainFailureSync(content) : nil
            let diagnostic = (lastStatus == -7 || lastStatus == -9) ? Self.readLastDiagnosticSync() : nil
            return (lastStatus, lastPayload, lastReportData, issue, diagnostic)
        }.value
        switch result.0 {
        case 1...: return (result.1, result.2)
        case -3: throw CoreProfileValidationError.busy
        case -7:
            if let diag = result.4 { throw ResourcePreparationError.detailedLimitExceeded(diag.localizedMessage) }
            throw ResourcePreparationError.limitExceeded
        case -8: throw ResourcePreparationError.unsupported
        case -9:
            if let diag = result.4 { throw ResourcePreparationError.detailedInvalidResource(diag.localizedMessage) }
            throw ResourcePreparationError.invalidResource
        case -10: throw ResourcePreparationError.geodataRequired
        default:
            if let issue = result.3 { throw issue }
            throw CoreProfileValidationError.invalidConfiguration
        }
    }

    private static func readLastDiagnosticSync() -> CoreResourceDiagnostic? {
        var output = Data(repeating: 0, count: 16 * 1024)
        let capacity = Int32(output.count)
        let length = output.withUnsafeMutableBytes { destination in
            VeluneLastResourceDiagnostic(destination.baseAddress!.assumingMemoryBound(to: CChar.self), capacity)
        }
        guard length > 0, length <= capacity else { return nil }
        return try? JSONDecoder().decode(CoreResourceDiagnostic.self, from: Data(output.prefix(Int(length))))
    }

    private static func explainFailureSync(_ content: Data) -> ConfigurationIssue? {
        var output = Data(repeating: 0, count: 16 * 1024)
        let capacity = Int32(output.count)
        let length = output.withUnsafeMutableBytes { destination in
            content.withUnsafeBytes { source in
                VeluneExplainConfigurationFailure(source.baseAddress!.assumingMemoryBound(to: CChar.self),
                    Int32(source.count), destination.baseAddress!.assumingMemoryBound(to: CChar.self), capacity)
            }
        }
        guard length > 0, length <= capacity else { return nil }
        return try? ConfigurationIssue.decode(Data(output.prefix(Int(length))), source: content)
    }
}
