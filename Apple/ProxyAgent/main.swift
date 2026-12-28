import Foundation
import Security
import SystemConfiguration

private struct SettingsFailure: Error {
    let result: ProxyResult
    let stage: String
    let osStatus: Int32?
    let scErrorCode: Int32?

    init(_ result: ProxyResult, stage: String, osStatus: Int32? = nil, scErrorCode: Int32? = nil) {
        self.result = result
        self.stage = stage
        self.osStatus = osStatus
        self.scErrorCode = scErrorCode
    }
}

private final class ProxySettings {
    private var authorization: AuthorizationRef?
    private let backup = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/dev.velune.proxy/lease.plist")

    private func primaryServiceID() -> String? {
        guard let store = SCDynamicStoreCreate(nil, "Velune" as CFString, nil, nil) else { return nil }
        for family in ["IPv4", "IPv6"] {
            let key = "State:/Network/Global/" + family
            if let id = (SCDynamicStoreCopyValue(store, key as CFString) as? [String: Any])?["PrimaryService"] as? String,
               !id.isEmpty {
                return id
            }
        }
        return nil
    }

    private func readCurrentProxies(serviceID: String) -> [String: Any]? {
        guard let prefs = SCPreferencesCreate(nil, "Velune" as CFString, nil),
              let service = SCNetworkServiceCopy(prefs, serviceID as CFString),
              let config = SCNetworkServiceCopyProtocol(service, kSCNetworkProtocolTypeProxies),
              SCNetworkProtocolGetEnabled(config) else {
            return nil
        }
        return SCNetworkProtocolGetConfiguration(config) as? [String: Any] ?? [:]
    }

    private func readLeaseRecord() -> (service: String, port: Int, previous: [String: Any], bypassDomains: [String]?)? {
        guard FileManager.default.fileExists(atPath: backup.path),
              let payload = try? Data(contentsOf: backup),
              let record = try? PropertyListSerialization.propertyList(from: payload, format: nil) as? [String: Any],
              let id = record["service"] as? String,
              let port = record["port"] as? Int,
              let previous = record["previous"] as? [String: Any] else {
            return nil
        }
        let bypass = (record["bypassDomains"] as? [String]).flatMap { $0.isEmpty ? nil : $0 }
        return (id, port, previous, bypass)
    }

    /// 只读检查活动网络、代理冲突与遗留租约，绝不申请写授权或弹系统弹窗。
    func inspect() -> ProxyInspectionReport {
        let lease = readLeaseRecord()
        guard let id = primaryServiceID() else {
            return ProxyInspectionReport(
                hasPrimaryService: false,
                primaryServiceID: nil,
                hasConflict: false,
                conflictKinds: [],
                pendingLeasePort: lease?.port,
                pendingLeaseService: lease?.service,
                appliedMatchesLease: false,
                errorResult: ProxyResult.noNetwork.rawValue
            )
        }
        let existing = readCurrentProxies(serviceID: id) ?? [:]
        let conflicts = ProxyLease.detectedConflicts(in: existing)
        let matchesLease: Bool
        if let lease, lease.service == id {
            matchesLease = ProxyLease.matchesAnyField(existing, port: lease.port)
        } else {
            matchesLease = false
        }
        // 若遗留租约本身指向当前端口，不应误报为“外部冲突”。
        let externalConflicts = matchesLease ? conflicts.filter { $0 != "HTTPEnable" && $0 != "HTTPSEnable" } : conflicts
        return ProxyInspectionReport(
            hasPrimaryService: true,
            primaryServiceID: id,
            hasConflict: !externalConflicts.isEmpty,
            conflictKinds: externalConflicts,
            pendingLeasePort: lease?.port,
            pendingLeaseService: lease?.service,
            appliedMatchesLease: matchesLease
        )
    }

    private func change(_ serviceID: String, _ transform: ([String: Any]) throws -> [String: Any]) throws -> [String: Any] {
        if authorization == nil {
            let status = AuthorizationCreate(nil, nil, [], &authorization)
            guard status == errAuthorizationSuccess else {
                throw SettingsFailure(.authorizationDenied, stage: "authorization", osStatus: status)
            }
        }
        guard let authorization else {
            throw SettingsFailure(.authorizationDenied, stage: "authorization")
        }
        guard let prefs = SCPreferencesCreateWithAuthorization(nil, "Velune" as CFString, nil, authorization) else {
            throw SettingsFailure(.authorizationDenied, stage: "preferencesCreate", scErrorCode: Int32(SCError()))
        }
        // 拆开持锁失败与授权拒绝，便于精确排查。
        guard SCPreferencesLock(prefs, false) else {
            let code = Int32(SCError())
            throw SettingsFailure(code == kSCStatusAccessError ? .authorizationDenied : .preferencesLockFailed,
                                  stage: "preferencesLock", scErrorCode: code)
        }
        defer { SCPreferencesUnlock(prefs) }
        guard let service = SCNetworkServiceCopy(prefs, serviceID as CFString),
              let config = SCNetworkServiceCopyProtocol(service, kSCNetworkProtocolTypeProxies),
              SCNetworkProtocolGetEnabled(config) else {
            throw SettingsFailure(.noNetwork, stage: "copyProtocol", scErrorCode: Int32(SCError()))
        }
        let existing = SCNetworkProtocolGetConfiguration(config) as? [String: Any] ?? [:]
        let next = try transform(existing)
        if !(existing as NSDictionary).isEqual(to: next) {
            guard SCNetworkProtocolSetConfiguration(config, next as CFDictionary) else {
                let code = Int32(SCError())
                throw SettingsFailure(code == kSCStatusAccessError ? .managedPolicyRestricted : .writeFailed,
                                      stage: "setConfiguration", scErrorCode: code)
            }
            guard SCPreferencesCommitChanges(prefs) else {
                throw SettingsFailure(.commitFailed, stage: "commitChanges", scErrorCode: Int32(SCError()))
            }
        }
        guard SCPreferencesApplyChanges(prefs) else {
            throw SettingsFailure(.applyFailed, stage: "applyChanges", scErrorCode: Int32(SCError()))
        }
        SCPreferencesSynchronize(prefs)
        guard let readService = SCNetworkServiceCopy(prefs, serviceID as CFString),
              let readConfig = SCNetworkServiceCopyProtocol(readService, kSCNetworkProtocolTypeProxies) else {
            return next
        }
        return SCNetworkProtocolGetConfiguration(readConfig) as? [String: Any] ?? next
    }

    func enable(port: Int, attemptID: String, bypassDomains: [String]? = nil) throws -> ProxyOperationReply {
        // 先安全恢复可能存在的遗留租约。
        if FileManager.default.fileExists(atPath: backup.path) {
            _ = try restore(expectedPort: 0)
        }
        guard let id = primaryServiceID() else {
            throw SettingsFailure(.noNetwork, stage: "primaryService")
        }
        let normalizedBypass = bypassDomains.flatMap { $0.isEmpty ? nil : $0 }
        do {
            let readback = try change(id) { existing in
                // 事务内二次核对冲突，防止检查与写入之间发生变化。
                let lease: ProxyLease
                do {
                    lease = try ProxyLease(service: id, port: port, existing: existing, bypassDomains: normalizedBypass)
                } catch let result as ProxyResult {
                    throw SettingsFailure(result, stage: "preflightConflict")
                }
                var record: [String: Any] = [
                    "service": id,
                    "port": port,
                    "attemptID": attemptID,
                    "previous": lease.previous
                ]
                if let normalizedBypass {
                    record["bypassDomains"] = normalizedBypass
                }
                let payload = try PropertyListSerialization.data(fromPropertyList: record, format: .binary, options: 0)
                try FileManager.default.createDirectory(at: backup.deletingLastPathComponent(),
                                                        withIntermediateDirectories: true,
                                                        attributes: [.posixPermissions: 0o700])
                try payload.write(to: backup, options: .atomic)
                return lease.enabled(existing)
            }
            guard ProxyLease.isApplied(readback, port: port) else {
                _ = try? restore(expectedPort: port)
                throw SettingsFailure(.readbackMismatch, stage: "readbackVerify")
            }
            return ProxyOperationReply(result: .ok, serviceID: id, appliedPort: port, stage: "readbackVerify")
        } catch let failure as SettingsFailure {
            if failure.result != .conflict && failure.result != .readbackMismatch && FileManager.default.fileExists(atPath: backup.path) {
                _ = try? restore(expectedPort: port)
            }
            throw failure
        } catch {
            if FileManager.default.fileExists(atPath: backup.path) {
                _ = try? restore(expectedPort: port)
            }
            throw SettingsFailure(.writeFailed, stage: "enable")
        }
    }

    func restore(expectedPort: Int) throws -> ProxyOperationReply {
        guard FileManager.default.fileExists(atPath: backup.path) else {
            return ProxyOperationReply(result: .ok, stage: "restoreNoLease")
        }
        guard let record = readLeaseRecord() else {
            throw SettingsFailure(.restoreFailed, stage: "readLease")
        }
        if expectedPort > 0 && record.port != expectedPort {
            // 若当前遗留记录与传入端口不同，仍保守按记录端口核对是否仍被占用。
            let current = readCurrentProxies(serviceID: record.service) ?? [:]
            if !ProxyLease.matchesAnyField(current, port: record.port) {
                try? FileManager.default.removeItem(at: backup)
                return ProxyOperationReply(result: .ok, serviceID: record.service, stage: "restoreAlreadyCleared")
            }
        }
        do {
            let lease = try ProxyLease(restoringService: record.service, port: record.port, previous: record.previous, bypassDomains: record.bypassDomains)
            let readback = try change(record.service, lease.restoring)
            guard !ProxyLease.matchesAnyField(readback, port: record.port) else {
                throw SettingsFailure(.restoreFailed, stage: "restoreVerify")
            }
            try FileManager.default.removeItem(at: backup)
            return ProxyOperationReply(result: .ok, serviceID: record.service, stage: "restoreVerified")
        } catch let failure as SettingsFailure {
            throw failure
        } catch {
            throw SettingsFailure(.restoreFailed, stage: "restore")
        }
    }
}

// 只接受同一用户、同一团队签名的宿主，接口不包含任意命令、文件路径或远端地址。
private final class Agent: NSObject, NSXPCListenerDelegate {
    let queue = DispatchQueue(label: "dev.velune.proxy.settings")
    let settings = ProxySettings()
    var owner: UUID?

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        guard connection.effectiveUserIdentifier == getuid() else { return false }
        let client = Client(agent: self)
        connection.exportedInterface = NSXPCInterface(with: VeluneProxyIPC.self)
        connection.exportedObject = client
        connection.invalidationHandler = { client.disconnected() }
        connection.resume()
        return true
    }
}

private final class Client: NSObject, VeluneProxyIPC {
    let agent: Agent
    let id = UUID()
    var closed = false
    init(agent: Agent) { self.agent = agent }

    func inspect(_ reply: @escaping (Data?) -> Void) {
        agent.queue.async { [self] in
            let report = agent.settings.inspect()
            reply(try? JSONEncoder().encode(report))
        }
    }

    func apply(_ port: Int, attemptID: String, reply: @escaping (Data?) -> Void) {
        apply(port, attemptID: attemptID, bypassDomains: [], reply: reply)
    }

    func apply(_ port: Int, attemptID: String, bypassDomains: [String], reply: @escaping (Data?) -> Void) {
        agent.queue.async { [self] in
            guard !closed, agent.owner == nil else {
                reply(try? JSONEncoder().encode(ProxyOperationReply(result: .conflict, stage: "ownerBusy")))
                return
            }
            do {
                let effectiveBypass = bypassDomains.isEmpty ? nil : bypassDomains
                let result = try agent.settings.enable(port: port, attemptID: attemptID, bypassDomains: effectiveBypass)
                agent.owner = id
                reply(try? JSONEncoder().encode(result))
            } catch let failure as SettingsFailure {
                reply(try? JSONEncoder().encode(ProxyOperationReply(
                    result: failure.result, osStatus: failure.osStatus, scErrorCode: failure.scErrorCode, stage: failure.stage
                )))
            } catch {
                reply(try? JSONEncoder().encode(ProxyOperationReply(result: .writeFailed, stage: "apply")))
            }
        }
    }

    func restore(_ expectedPort: Int, reply: @escaping (Data?) -> Void) {
        agent.queue.async { [self] in
            guard agent.owner == nil || agent.owner == id else {
                reply(try? JSONEncoder().encode(ProxyOperationReply(result: .conflict, stage: "ownerBusy")))
                return
            }
            do {
                let result = try agent.settings.restore(expectedPort: expectedPort)
                agent.owner = nil
                reply(try? JSONEncoder().encode(result))
            } catch let failure as SettingsFailure {
                reply(try? JSONEncoder().encode(ProxyOperationReply(
                    result: .restoreFailed, osStatus: failure.osStatus, scErrorCode: failure.scErrorCode, stage: failure.stage
                )))
            } catch {
                reply(try? JSONEncoder().encode(ProxyOperationReply(result: .restoreFailed, stage: "restore")))
            }
        }
    }

    func disconnected() {
        agent.queue.async { [self] in
            closed = true
            guard agent.owner == id else { return }
            agent.owner = nil
            do { _ = try agent.settings.restore(expectedPort: 0) }
            catch { NSLog("微澜退出后未能恢复代理，保留恢复记录。") }
        }
    }
}

private let agent = Agent()
private let listener = NSXPCListener(machServiceName: ProxyIPC.name)
listener.setConnectionCodeSigningRequirement(ProxyIPC.requirement("dev.velune"))
listener.delegate = agent
listener.resume()
dispatchMain()
