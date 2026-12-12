import Foundation

// 输入只有已校验的冻结 YAML；白名单回复没有 provider 下载来源或节点凭据。
enum CoreResourceRules {
    static func read(_ yaml: Data, query: ResourceRuleQuery) async throws -> FrozenRuleReply {
        try query.validate()
        guard !yaml.isEmpty, yaml.count <= SnapshotReader.maximumSize else { throw PreparationCacheError.invalidEntry }
        let request = try JSONEncoder().encode(query)
        guard request.count <= 2048 else { throw PreparationCacheError.invalidEntry }
        let result: (Int32, Data) = await Task.detached {
            var output = Data(repeating: 0, count: FrozenRuleReply.maximumBytes)
            let capacity = Int32(output.count)
            let status = output.withUnsafeMutableBytes { buffer in
                yaml.withUnsafeBytes { source in
                    request.withUnsafeBytes { command in
                        VeluneReadResourceRules(source.baseAddress!.assumingMemoryBound(to: CChar.self), Int32(source.count),
                            command.baseAddress!.assumingMemoryBound(to: CChar.self), Int32(command.count),
                            buffer.baseAddress!.assumingMemoryBound(to: CChar.self), capacity)
                    }
                }
            }
            return (status, status > 0 ? Data(output.prefix(Int(status))) : Data())
        }.value
        try Task.checkCancellation()
        guard result.0 > 0 else { throw ResourcePreparationError.invalidResource }
        let reply = try JSONDecoder().decode(FrozenRuleReply.self, from: result.1)
        try reply.validate(for: query)
        return reply
    }
}
