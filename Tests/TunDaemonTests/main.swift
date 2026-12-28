import Foundation

// 纯 IPC 模型编解码与资源文件名安全校验，无需 root 或注册守护进程。
let safeNames = ["GeoIP.dat", "GeoSite.dat", "Country.mmdb", "rule-01_a.mrs", "abc.yaml"]
for name in safeNames {
    precondition(TunIPC.isSafeResourceFilename(name), "合法文件名被拒绝: \(name)")
}

let unsafeNames = ["", ".", "..", "../GeoIP.dat", "dir/file.dat", "a\\b.dat", "a..b.dat", "bad name.dat", String(repeating: "a", count: 129)]
for name in unsafeNames {
    precondition(!TunIPC.isSafeResourceFilename(name), "非法文件名未被拦截: \(name)")
}

let options = TunStartOptions(stack: "gvisor", mtu: 12000, strictRoute: true, enableMixedPort: true, mixedPort: 7890, allowLAN: false)
precondition(options.mtu == 9000)
let decodedOpts = try JSONDecoder().decode(TunStartOptions.self, from: JSONEncoder().encode(options))
precondition(decodedOpts == options)

let reply = TunOperationReply(result: .permissionDenied, stage: "euidCheck", deviceName: nil, boundPort: nil, detail: "uid=501")
let decodedReply = try JSONDecoder().decode(TunOperationReply.self, from: JSONEncoder().encode(reply))
precondition(decodedReply.daemonResult == .permissionDenied)
precondition(decodedReply.detail == "uid=501")

let inspect = TunDaemonInspection(running: true, isRoot: true, deviceName: "utun4", boundPort: 7890, protocolVersion: 1)
let decodedInspect = try JSONDecoder().decode(TunDaemonInspection.self, from: JSONEncoder().encode(inspect))
precondition(decodedInspect == inspect)

let transfer = TunResourceTransfer(filename: "Country.mmdb", byteCount: 1024, digest: "abcd")
let decodedTransfer = try JSONDecoder().decode(TunResourceTransfer.self, from: JSONEncoder().encode(transfer))
precondition(decodedTransfer == transfer)

precondition(TunIPC.maxControlReplyBytes == 12 * 1024, "maxControlReplyBytes 必须与 CoreBridge.MaxControlSize (12288) 保持一致")

print("TUN 守护进程 IPC 编解码、选项收敛与文件名安全校验通过")
