import Foundation

enum ControlProbe {
    static func run() async -> String {
        await Task.detached {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("velune-controls-" + UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: directory) }
            do {
                let yaml = Data("""
                mode: rule
                proxies:
                  - {name: A, type: direct}
                  - {name: B, type: direct}
                proxy-groups:
                  - name: Choice
                    type: select
                    proxies: [A, B]
                    url: http://127.0.0.1:9
                rules: ["MATCH,Choice"]
                dns:
                  enable: true
                  enhanced-mode: redir-host
                  nameserver: [127.0.0.1]
                """.utf8)
                let runtime = try PacketRuntime(configuration: yaml, directory: directory, outboundInterface: "")
                defer { runtime.stop() }
                let groups = try runtime.control(CoreControlRequest(.groups, limit: 1))
                guard groups.groups?.items.count == 1, groups.groups?.nextOffset != nil else { return "策略组分页验证失败" }
                let selected = try runtime.control(CoreControlRequest(.select, group: "Choice", node: "B"))
                guard selected.selection?.selected == "B" else { return "节点选择验证失败" }
                let members = try runtime.control(CoreControlRequest(.members, group: "Choice", query: "B"))
                guard members.members?.items.first?.name == "B" else { return "节点查询验证失败" }
                for mode in ProxyMode.allCases {
                    let changed = try runtime.control(CoreControlRequest(.setMode, mode: mode))
                    guard changed.mode == mode else { return "模式切换验证失败" }
                }
                return "实际内核分页、节点选择与模式切换通过"
            } catch {
                return "内核控制验证失败"
            }
        }.value
    }
}
