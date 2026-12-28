import Foundation

// 纯字典与报告编解码测试，无需注册助手或读写实际系统代理。
let original: [String: Any] = ["HTTPEnable": 0, "HTTPProxy": "previous.invalid", "HTTPPort": 8080,
                               "ExceptionsList": ["localhost"]]
let lease = try ProxyLease(service: "test", port: 55001, existing: original)
let applied = lease.enabled(original)
precondition(ProxyLease.isApplied(applied, port: lease.port))
precondition(!ProxyLease.isApplied(applied, port: lease.port + 1))
precondition(ProxyLease.matchesAnyField(applied, port: lease.port))
precondition(NSDictionary(dictionary: lease.restoring(applied)).isEqual(to: original))

var edited = applied
edited["HTTPProxy"] = "other.invalid"
edited["ExceptionsList"] = ["example.invalid"]
precondition(!ProxyLease.isApplied(edited, port: lease.port))
let restored = lease.restoring(edited)
precondition(restored["HTTPProxy"] as? String == "other.invalid")
precondition(restored["ExceptionsList"] as? [String] == ["example.invalid"])
precondition(restored["HTTPSProxy"] == nil && restored["HTTPSEnable"] == nil && restored["HTTPSPort"] == nil)

// 部分字段被外部改写时，仍保守保留外部字段，仅清除仍指向本次端口的字段。
var partial = applied
partial["HTTPSProxy"] = "corp.invalid"
partial["HTTPSPort"] = 8888
let partialRestored = lease.restoring(partial)
precondition(partialRestored["HTTPSProxy"] as? String == "corp.invalid")
precondition(partialRestored["HTTPProxy"] as? String == "previous.invalid")

// 冲突检测 covering HTTP/HTTPS/SOCKS/PAC/AutoDiscovery
for key in ["HTTPEnable", "HTTPSEnable", "SOCKSEnable", "ProxyAutoConfigEnable", "ProxyAutoDiscoveryEnable"] {
    let detected = ProxyLease.detectedConflicts(in: [key: 1])
    precondition(detected == [key])
    do {
        _ = try ProxyLease(service: "test", port: 55001, existing: [key: 1])
        fatalError("未拒绝冲突的代理设置")
    } catch ProxyResult.conflict {}
}

// 恢复历史租约时允许 previous 中存在原字段，并验证端口边界
let restoringLease = try ProxyLease(restoringService: "test", port: 55001, previous: ["HTTPEnable": 0])
precondition(restoringLease.port == 55001)
for port in [-1, 0, 1023, 65536] {
    do {
        _ = try ProxyLease(service: "test", port: port, existing: [:])
        fatalError("未拒绝无效端口")
    } catch ProxyResult.writeFailed {}
}

// 编解码校验
let reply = ProxyOperationReply(result: .preferencesLockFailed, osStatus: nil, scErrorCode: 1002, serviceID: "svc", appliedPort: nil, stage: "preferencesLock")
let decodedReply = try JSONDecoder().decode(ProxyOperationReply.self, from: JSONEncoder().encode(reply))
precondition(decodedReply.proxyResult == .preferencesLockFailed)
precondition(decodedReply.scErrorCode == 1002)

let report = ProxyInspectionReport(hasPrimaryService: true, primaryServiceID: "svc", hasConflict: true, conflictKinds: ["SOCKSEnable"], pendingLeasePort: 55001, pendingLeaseService: "svc", appliedMatchesLease: false)
let decodedReport = try JSONDecoder().decode(ProxyInspectionReport.self, from: JSONEncoder().encode(report))
precondition(decodedReport == report)

let req = ProxyIPC.requirement("dev.velune.proxy", teamIdentifier: "TEAM123456")
precondition(req.contains("identifier \"dev.velune.proxy\"") && req.contains("certificate leaf[subject.OU] = \"TEAM123456\""))
let fallbackReq = ProxyIPC.requirement("dev.velune.proxy", teamIdentifier: nil)
precondition(fallbackReq.contains("certificate leaf[subject.OU] = \"\(ProxyIPC.fallbackTeamIdentifier)\""))

// 绕过列表写入、恢复与外部修改保留校验
let bypassOriginal: [String: Any] = ["HTTPEnable": 0, "ExceptionsList": ["corp.internal"], "ExcludeSimpleHostnames": 0]
let desiredBypass = ["127.0.0.1", "localhost", "*.local", "<local>"]
let bypassLease = try ProxyLease(service: "test", port: 55002, existing: bypassOriginal, bypassDomains: desiredBypass)
let bypassApplied = bypassLease.enabled(bypassOriginal)
precondition(bypassApplied["ExceptionsList"] as? [String] == desiredBypass)
precondition(bypassApplied["ExcludeSimpleHostnames"] as? Int == 1)
let bypassRestored = bypassLease.restoring(bypassApplied)
precondition(bypassRestored["ExceptionsList"] as? [String] == ["corp.internal"])
precondition(bypassRestored["ExcludeSimpleHostnames"] as? Int == 0)

var userEditedBypass = bypassApplied
userEditedBypass["ExceptionsList"] = ["custom.override"]
let keptEditedBypass = bypassLease.restoring(userEditedBypass)
precondition(keptEditedBypass["ExceptionsList"] as? [String] == ["custom.override"])
precondition(keptEditedBypass["ExcludeSimpleHostnames"] as? Int == 1)

print("系统代理生效、冲突、保守恢复、绕过列表、端口校验与 IPC 编解码通过")
