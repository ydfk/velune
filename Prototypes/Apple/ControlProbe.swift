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
                let profileID = UUID(), store = DeviceRoutingStore(container: directory.appendingPathComponent("preferences"))
                let core = try PacketRuntime(configuration: yaml, directory: directory.appendingPathComponent("core"), outboundInterface: "")
                let runtime = DeviceRoutingRuntime(core: core, store: store, profileID: profileID)
                defer { runtime.stop() }
                let groups = try runtime.control(CoreControlRequest(.groups, limit: 1))
                guard groups.groups?.items.count == 1, groups.groups?.nextOffset != nil else { return "策略组分页验证失败" }
                let selected = try runtime.control(CoreControlRequest(.select, group: "Choice", node: "B"))
                guard selected.selection?.selected == "B", selected.persistence == .saved else { return "节点选择验证失败" }
                let members = try runtime.control(CoreControlRequest(.members, group: "Choice", query: "B"))
                guard members.members?.items.first?.name == "B" else { return "节点查询验证失败" }
                for mode in ProxyMode.allCases {
                    let changed = try runtime.control(CoreControlRequest(.setMode, mode: mode))
                    guard changed.mode == mode, changed.persistence == .saved else { return "模式切换验证失败" }
                }
                _ = try runtime.control(CoreControlRequest(.select, group: "Choice", node: "A"))
                let preparation = RoutingPreparationIdentity(sourceRevisionID: UUID(), yaml: yaml)
                _ = try store.queue(profileID: profileID, preparation: preparation, group: "Choice",
                    choice: RoutingNodeChoice(node: "B", nodeType: "Direct", groupType: "Selector"))
                runtime.stop()
                let restartedCore = try PacketRuntime(configuration: yaml, directory: directory.appendingPathComponent("restarted"), outboundInterface: "")
                let restarted = DeviceRoutingRuntime(core: restartedCore, store: store, profileID: profileID, preparation: preparation)
                defer { restarted.stop() }
                let restored = try restarted.control(CoreControlRequest(.members, group: "Choice", query: "B"))
                guard restarted.restoration?.preselection?.appliedChoices == 1,
                      try store.pendingIntent(profileID: profileID) == nil, restored.members?.group.selected == "B",
                      try restarted.control(CoreControlRequest(.mode)).mode == .direct else { return "本机选择恢复验证失败" }
                restarted.stop()
                let reducedYAML = Data(String(decoding: yaml, as: UTF8.self)
                    .replacingOccurrences(of: "  - {name: B, type: direct}\n", with: "")
                    .replacingOccurrences(of: "proxies: [A, B]", with: "proxies: [A]").utf8)
                let changedCore = try PacketRuntime(configuration: reducedYAML, directory: directory.appendingPathComponent("changed"), outboundInterface: "")
                let changed = DeviceRoutingRuntime(core: changedCore, store: store, profileID: profileID)
                defer { changed.stop() }
                guard changed.restoration?.unavailableChoices == 1,
                      try changed.control(CoreControlRequest(.members, group: "Choice")).members?.group.selected == "A"
                else { return "失效节点恢复验证失败" }
                return "实际内核分页、节点选择、模式与离线预选应用通过"
            } catch {
                return "内核控制验证失败"
            }
        }.value
    }
}
