import Foundation

enum RuntimeProbe {
    private enum Failure: Error { case unavailableDNS, unexpectedOutput, stillRunning }

    static func run() -> String {
        do {
            try verify()
            #if DEBUG
            if ProcessInfo.processInfo.environment["VELUNE_PROBE_ENCRYPTED_DNS"] == "1" {
                try EncryptedDNSProbe.verify()
                return "配置加载、超时、停止与重启通过；受控 DoT/DoH2/DoH3/DoQ 数据包通过"
            }
            #endif
            return "配置加载、超时、停止与重启通过"
        } catch {
            return "运行时验证失败"
        }
    }

    static func verify() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("velune-probe-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let configuration = Data("""
        mode: rule
        ipv6: true
        rules:
          - MATCH,DIRECT
        dns:
          enable: true
          enhanced-mode: redir-host
          nameserver: [127.0.0.1]
        """.utf8)
        let first = try PacketRuntime(configuration: configuration, directory: directory, outboundInterface: "")
        defer { first.stop() }
        guard first.dnsReady else { throw Failure.unavailableDNS }
        let connections = try first.control(CoreControlRequest(.connections))
        guard let page = connections.connections, page.items.isEmpty, page.activeTotal == 0,
              page.upload == 0, page.download == 0 else { throw Failure.unexpectedOutput }
        do {
            _ = try first.control(CoreControlRequest(.closeConnection, connectionID: UUID().uuidString.lowercased()))
            throw Failure.unexpectedOutput
        } catch CoreControlFailure.notFound {}

        let logs = try first.control(CoreControlRequest(.logs))
        guard logs.logs?.items.contains(where: { $0.kind == .runtimeReady }) == true else { throw Failure.unexpectedOutput }
        _ = try first.control(CoreControlRequest(.setLogLevel, logLevel: .error))
        let cleared = try first.control(CoreControlRequest(.clearLogs))
        guard cleared.logs?.items.isEmpty == true else { throw Failure.unexpectedOutput }
        let scopes = try first.control(CoreControlRequest(.ruleScopes))
        guard let main = scopes.ruleScopes?.items.first, main.id == 0, main.ruleCount == 1 else { throw Failure.unexpectedOutput }
        let rules = try first.control(CoreControlRequest(.rules))
        guard rules.rules?.items.first?.type == "Match", rules.rules?.items.first?.target == "DIRECT" else { throw Failure.unexpectedOutput }
        let field = try first.control(CoreControlRequest(.ruleText, ruleIndex: 0, ruleField: .payload))
        guard field.ruleText?.text == "", field.ruleText?.totalBytes == 0 else { throw Failure.unexpectedOutput }
        guard try first.pull() == nil else { throw Failure.unexpectedOutput }
        first.stop()
        do {
            _ = try first.pull()
            throw Failure.stillRunning
        } catch PacketRuntimeError.stopped {}
        let second = try PacketRuntime(configuration: configuration, directory: directory, outboundInterface: "")
        second.stop()
    }
}
