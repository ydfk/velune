import Foundation

private enum ConfigurationIssueProbeError: Error { case failed }
enum ConfigurationIssueProbe {
    nonisolated private static func inspect(_ content: Data, capacity: Int32 = 1024) throws -> (Data, ConfigurationIssue) {
        var output = Data(repeating: 0xa5, count: Int(capacity) + 2)
        let count = output.withUnsafeMutableBytes { destination in
            content.withUnsafeBytes { source in
                VeluneExplainConfigurationFailure(source.baseAddress!.assumingMemoryBound(to: CChar.self), Int32(source.count),
                    destination.baseAddress!.assumingMemoryBound(to: CChar.self).advanced(by: 1), capacity)
            }
        }
        guard count > 0, count <= capacity, output.first == 0xa5, output.last == 0xa5 else { throw ConfigurationIssueProbeError.failed }
        let data = Data(output[1..<(1 + Int(count))])
        return (data, try ConfigurationIssue.decode(data, source: content))
    }
    static func verify() async throws {
        let source = Data("mode: rule\nrules:\n  - MATCH,Missing-private-marker\n".utf8)
        let (encoded, issue) = try inspect(source)
        guard issue.code == .missingReference, issue.position?.line == 3,
              !String(decoding: encoded, as: UTF8.self).contains("private-marker"),
              VeluneExplainConfigurationFailure(nil, 1, nil, 0) < 0 else { throw ConfigurationIssueProbeError.failed }
        var untouched = Data(repeating: 0xa5, count: 32)
        let short = untouched.withUnsafeMutableBytes { output in
            source.withUnsafeBytes { input in
                VeluneExplainConfigurationFailure(input.baseAddress!.assumingMemoryBound(to: CChar.self), Int32(input.count),
                    output.baseAddress!.assumingMemoryBound(to: CChar.self), 1)
            }
        }
        guard short < 0, untouched.allSatisfy({ $0 == 0xa5 }) else { throw ConfigurationIssueProbeError.failed }
        let concurrent = await withTaskGroup(of: String?.self) { group in
            for index in 0..<16 {
                group.addTask {
                    let candidate = Data(("# request \(index)\n" + String(decoding: source, as: UTF8.self)).utf8)
                    guard let (_, result) = try? inspect(candidate), result.matches(candidate), result.position?.line == 4 else { return nil }
                    return result.sourceSHA256
                }
            }
            var identities = Set<String>()
            for await identity in group { if let identity { identities.insert(identity) } }
            return identities.count
        }
        guard concurrent == 16 else { throw ConfigurationIssueProbeError.failed }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("velune-issue-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let validator = try CoreProfileValidator(directory: root.appendingPathComponent("validation"))
        for (content, expected) in [
            (source, ConfigurationIssue.Code.missingReference),
            (Data("mode: rule\nrules: [\n".utf8), .yamlSyntax),
            (Data("proxies: [{name: A, type: not-supported, password: private-marker}]\nrules: ['MATCH,DIRECT']\n".utf8), .coreRejected),
            (Data([0xff]), .encoding)
        ] {
            do { try await validator.validate(content); throw ConfigurationIssueProbeError.failed }
            catch let result as ConfigurationIssue {
                guard result.matches(content), result.code == expected,
                      !result.message(scope: .submitted).contains("private-marker") else { throw ConfigurationIssueProbeError.failed }
                if expected == .coreRejected { guard result.position == nil else { throw ConfigurationIssueProbeError.failed } }
            }
        }
        let library = try ProfileLibrary(root: root.appendingPathComponent("library"),
            secrets: KeychainProfileSecrets(service: "dev.velune.prototype.configuration-issue"),
            fetcher: SubscriptionDownloader(), validator: validator)
        let valid = Data("mode: rule\nrules: ['MATCH,DIRECT']\n".utf8)
        let record = try await library.importLocal(name: "Synthetic validation", content: valid)
        do { _ = try await library.editLocal(record.id, content: source); throw ConfigurationIssueProbeError.failed }
        catch let result as ConfigurationIssue {
            guard result.position?.line == 3, result.scope == .submitted else { throw ConfigurationIssueProbeError.failed }
        }
        guard try await library.content(for: record.id) == valid else { throw ConfigurationIssueProbeError.failed }
        _ = try await library.remove(record.id)
    }
    static func run() async -> String {
        do { try await verify(); return "原文诊断、实际校验、ABI 边界及并发身份隔离通过" }
        catch { return "原文诊断验证失败" }
    }
}
