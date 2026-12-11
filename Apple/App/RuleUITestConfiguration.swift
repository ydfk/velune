#if DEBUG && targetEnvironment(simulator)
import Foundation

// 合成配置交给实际 Mihomo 解析；不替换规则读取回执，也不访问外部资源。
enum RuleUITestConfiguration {
    static func make(base: Data) -> Data {
        var rules = "rules:\n"
        for index in 0..<40 { rules += " - DOMAIN-SUFFIX,route-\(index).velune.test,Choice\n" }
        rules += " - DOMAIN-REGEX," + String(repeating: "长条件", count: 220) + "终点,Choice\n"
        rules += " - RULE-SET,local-domains,Choice\n - SUB-RULE,(NETWORK,TCP),媒体与工作\n"
        rules += " - AND,((NETWORK,TCP),(DOMAIN-SUFFIX,logic.velune.test)),Choice\n - MATCH,Choice"
        let suffix = """

        rule-providers:
          local-domains:
            type: inline
            behavior: domain
            payload: ['+.provider.velune.test']
        sub-rules:
          备用: ['MATCH,REJECT']
          媒体与工作: ['DOMAIN-SUFFIX,video.velune.test,Choice', 'MATCH,DIRECT']
        """
        return Data((String(decoding: base, as: UTF8.self).replacingOccurrences(of: "rules: [\"MATCH,Choice\"]", with: rules) + suffix).utf8)
    }
}
#endif
