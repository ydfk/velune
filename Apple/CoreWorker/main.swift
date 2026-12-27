import Foundation

// 无特权、无网络权限的短生命周期计算进程：只执行单次核心规划、编译、校验、目录构建或 URI 转换。
// 宿主进程运行 Mac 系统代理期间，通过此隔离进程校验候选配置，避免触发同进程 activeRuntime 互斥。
private let maxInputBytes = 64 * 1024 * 1024

private struct CompileEnvelope: Codable {
    let status: Int32
    let yamlBase64: String?
    let reportBase64: String?
    let issueBase64: String?
    let diagnosticBase64: String?
}

private func lastResourceDiagnostic() -> Data? {
    var output = Data(repeating: 0, count: 16 * 1024)
    let capacity = Int32(output.count)
    let length = output.withUnsafeMutableBytes { destination in
        VeluneLastResourceDiagnostic(destination.baseAddress!.assumingMemoryBound(to: CChar.self), capacity)
    }
    guard length > 0, length <= capacity else { return nil }
    return Data(output.prefix(Int(length)))
}

private func readBoundedStdin(limit: Int) -> Data? {
    var result = Data()
    let handle = FileHandle.standardInput
    while true {
        let chunk = handle.availableData
        if chunk.isEmpty { break }
        if chunk.count > limit - result.count { return nil }
        result.append(chunk)
    }
    return result
}

private func writeAllStdout(_ data: Data) {
    FileHandle.standardOutput.write(data)
}

private func explainIssue(_ content: Data) -> Data? {
    var output = Data(repeating: 0, count: 16 * 1024)
    let capacity = Int32(output.count)
    let length = output.withUnsafeMutableBytes { destination in
        content.withUnsafeBytes { source in
            VeluneExplainConfigurationFailure(
                source.baseAddress!.assumingMemoryBound(to: CChar.self),
                Int32(source.count),
                destination.baseAddress!.assumingMemoryBound(to: CChar.self),
                capacity
            )
        }
    }
    guard length > 0, length <= capacity else { return nil }
    return Data(output.prefix(Int(length)))
}

let arguments = CommandLine.arguments
guard arguments.count >= 2 else { exit(2) }
let command = arguments[1]
guard let input = readBoundedStdin(limit: maxInputBytes) else { exit(7) }

switch command {
case "plan-resources":
    guard !input.isEmpty else { exit(1) }
    var status: Int32 = -1
    var resultData = Data()
    for size in [1024 * 1024, 4 * 1024 * 1024] {
        var output = Data(repeating: 0, count: size)
        let capacity = Int32(output.count)
        status = output.withUnsafeMutableBytes { target in
            input.withUnsafeBytes { source in
                VelunePlanResources(source.baseAddress!.assumingMemoryBound(to: CChar.self), Int32(input.count),
                                    target.baseAddress!.assumingMemoryBound(to: CChar.self), capacity)
            }
        }
        if status == -11 { continue }
        if status > 0 { resultData = Data(output.prefix(Int(status))) }
        break
    }
    guard status > 0 else { exit(status == 0 ? 1 : -status) }
    writeAllStdout(resultData)

case "plan-resources-inputs":
    guard arguments.count >= 3, !input.isEmpty else { exit(2) }
    let workspace = arguments[2]
    var status: Int32 = -1
    var resultData = Data()
    for size in [1024 * 1024, 4 * 1024 * 1024] {
        var output = Data(repeating: 0, count: size)
        let capacity = Int32(output.count)
        status = output.withUnsafeMutableBytes { target in
            input.withUnsafeBytes { source in
                workspace.withCString { path in
                    VelunePlanResourcesWithInputs(source.baseAddress!.assumingMemoryBound(to: CChar.self), Int32(input.count),
                                                  path, target.baseAddress!.assumingMemoryBound(to: CChar.self), capacity)
                }
            }
        }
        if status == -11 { continue }
        if status > 0 { resultData = Data(output.prefix(Int(status))) }
        break
    }
    guard status > 0 else { exit(status == 0 ? 1 : -status) }
    writeAllStdout(resultData)

case "compile-resources":
    guard arguments.count >= 4, !input.isEmpty else { exit(2) }
    let workspace = arguments[2]
    let targetName = arguments[3]
    let optionsJSON: Data? = arguments.count >= 5 && !arguments[4].isEmpty ? Data(base64Encoded: arguments[4]) : nil
    var status: Int32 = -1
    var yamlData = Data()
    var reportData: Data?
    for size in [4 * 1024 * 1024, 16 * 1024 * 1024, maxInputBytes] {
        var output = Data(repeating: 0, count: size)
        var report = Data(repeating: 0, count: 64 * 1024)
        let capacity = Int32(output.count)
        let reportCapacity = Int32(report.count)
        var reportLength: Int32 = 0
        status = output.withUnsafeMutableBytes { target in
            input.withUnsafeBytes { source in
                workspace.withCString { path in
                    targetName.withCString { targetCStr in
                        report.withUnsafeMutableBytes { reportDest in
                            if let optionsJSON, !optionsJSON.isEmpty {
                                return optionsJSON.withUnsafeBytes { optsPtr in
                                    VeluneCompileResourcesWithOptions(
                                        source.baseAddress!.assumingMemoryBound(to: CChar.self), Int32(input.count),
                                        path, targetCStr,
                                        optsPtr.baseAddress?.assumingMemoryBound(to: CChar.self), Int32(optionsJSON.count),
                                        target.baseAddress!.assumingMemoryBound(to: CChar.self), capacity,
                                        reportDest.baseAddress?.assumingMemoryBound(to: CChar.self), reportCapacity, &reportLength
                                    )
                                }
                            }
                            return VeluneCompileResourcesForTarget(
                                source.baseAddress!.assumingMemoryBound(to: CChar.self), Int32(input.count),
                                path, targetCStr,
                                target.baseAddress!.assumingMemoryBound(to: CChar.self), capacity,
                                reportDest.baseAddress?.assumingMemoryBound(to: CChar.self), reportCapacity, &reportLength
                            )
                        }
                    }
                }
            }
        }
        if status == -11 { continue }
        if status > 0 {
            yamlData = Data(output.prefix(Int(status)))
            reportData = (reportLength > 0 && reportLength <= reportCapacity) ? Data(report.prefix(Int(reportLength))) : nil
        }
        break
    }
    let envelope: CompileEnvelope
    if status > 0 {
        envelope = CompileEnvelope(
            status: status,
            yamlBase64: yamlData.base64EncodedString(),
            reportBase64: reportData?.base64EncodedString(),
            issueBase64: nil,
            diagnosticBase64: nil
        )
    } else {
        let issueData = status == -1 ? explainIssue(input) : nil
        let diagnosticData = (status == -7 || status == -9) ? lastResourceDiagnostic() : nil
        envelope = CompileEnvelope(
            status: status,
            yamlBase64: nil,
            reportBase64: nil,
            issueBase64: issueData?.base64EncodedString(),
            diagnosticBase64: diagnosticData?.base64EncodedString()
        )
    }
    guard let encoded = try? JSONEncoder().encode(envelope) else { exit(1) }
    writeAllStdout(encoded)

case "build-catalog":
    guard arguments.count >= 3, !input.isEmpty else { exit(2) }
    let workspace = arguments[2]
    var output = Data(repeating: 0, count: 2 * 1024 * 1024)
    let capacity = Int32(output.count)
    let status = output.withUnsafeMutableBytes { target in
        input.withUnsafeBytes { source in
            workspace.withCString { path in
                VeluneBuildNodeCatalog(source.baseAddress!.assumingMemoryBound(to: CChar.self), Int32(input.count),
                                       path, target.baseAddress!.assumingMemoryBound(to: CChar.self), capacity)
            }
        }
    }
    guard status > 0 else { exit(status == 0 ? 1 : -status) }
    writeAllStdout(Data(output.prefix(Int(status))))

case "explain-failure":
    guard !input.isEmpty else { exit(1) }
    if let data = explainIssue(input) {
        writeAllStdout(data)
    }

case "convert-uris":
    guard arguments.count >= 3, !input.isEmpty else { exit(2) }
    let workspace = arguments[2]
    var output = Data(repeating: 0, count: 512 * 1024)
    let capacity = Int32(output.count)
    let status = output.withUnsafeMutableBytes { target in
        input.withUnsafeBytes { source in
            workspace.withCString { path in
                VeluneConvertNodeURIs(source.baseAddress!.assumingMemoryBound(to: CChar.self), Int32(input.count),
                                      path, target.baseAddress!.assumingMemoryBound(to: CChar.self), capacity)
            }
        }
    }
    guard status > 0 else { exit(status == 0 ? 1 : -status) }
    writeAllStdout(Data(output.prefix(Int(status))))

default:
    exit(2)
}
