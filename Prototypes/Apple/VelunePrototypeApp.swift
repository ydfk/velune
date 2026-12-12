import CryptoKit
import SwiftUI
#if VELUNE_CLOUDKIT_PROBE
import CloudKit
#endif

@main
struct VelunePrototypeApp: App {
    var body: some Scene {
        WindowGroup { PrototypeView() }
    }
}

private struct PrototypeView: View {
    @State private var coreResult = "待验证"
    @State private var runtimeResult = "待验证"
    @State private var libraryResult = "待验证"
    @State private var controlResult = "待验证"
    @State private var configurationIssueResult = "待验证"
    @State private var resourceResult = "待验证"
    @State private var attachmentResult = "待验证"
    @State private var preparationResult = "待验证"
    @State private var keychainResult = "待验证"
    @State private var inboundResult = "待验证"
    @State private var pipelineResult = "待验证"
    @State private var bootstrapResult = "待验证"
    @State private var transportResult = "待验证"
    @State private var journalResult = "待验证"
    @State private var backupResult = "待验证"
    @State private var cipherResult = "待验证"
    @State private var cloudResult = "待配置 CloudKit 容器和签名能力"
    @State private var running = false

    var body: some View {
        NavigationStack {
            Form {
                Section("P1 · Apple 集成原型") {
                    Text("微澜 Velune").font(.title2.bold())
                    Text("验证公开接口与加密流程；此原型尚未建立系统隧道。")
                        .foregroundStyle(.secondary)
                }
                Section("本机验证") {
                    LabeledContent("Mihomo 协议栈", value: coreResult)
                        .accessibilityIdentifier("core-result")
                    LabeledContent("内核运行时", value: runtimeResult)
                    LabeledContent("配置资料库", value: libraryResult)
                    LabeledContent("节点与模式", value: controlResult)
                    LabeledContent("原文错误诊断", value: configurationIssueResult)
                    LabeledContent("资源与快照", value: resourceResult)
                    LabeledContent("本地附件与缓存", value: attachmentResult)
                    LabeledContent("准备与缓存", value: preparationResult)
                    LabeledContent("同步日志", value: journalResult)
                    LabeledContent("云端传输数据层", value: transportResult)
                    LabeledContent("同步密钥引导", value: bootstrapResult)
                    LabeledContent("资料同步链路", value: pipelineResult)
                    LabeledContent("远端资料应用", value: inboundResult)
                    LabeledContent("本机钥匙串", value: keychainResult)
                    LabeledContent("加密备份与恢复", value: backupResult)
                    LabeledContent("配置加密", value: cipherResult)
                        .accessibilityIdentifier("cipher-result")
                    Button("执行本机验证", action: runChecks)
                        .disabled(running)
                        .accessibilityIdentifier("run-checks")
                        .buttonStyle(.glassProminent)
                }
                Section("iCloud") {
                    Text(cloudResult)
                    #if VELUNE_CLOUDKIT_PROBE
                    Button("检查 iCloud 账号") {
                        Task {
                            do {
                                let status = try await CKContainer.default().accountStatus()
                                cloudResult = status == .available ? "账号可用，尚未验证跨设备同步" : "账号不可用：\(status.rawValue)"
                            } catch {
                                cloudResult = "iCloud 检查失败，请检查容器、签名和系统账号"
                            }
                        }
                    }
                    Button("验证合成配置云端往返") {
                        Task {
                            cloudResult = "验证中"
                            do {
                                cloudResult = try await CloudProbe().verifyRoundTrip()
                            } catch CloudProbeError.keyMissing {
                                cloudResult = "云端记录已到达，等待 iCloud 钥匙串；未覆盖原记录"
                            } catch {
                                cloudResult = "验证失败，请检查 iCloud、容器或冲突；未覆盖原记录"
                            }
                        }
                    }
                    #endif
                }
                Section("运行范围") {
                    Text("核心版本：Mihomo v1.19.34；含已记录的必要并发修复补丁。")
                    Text("不会更改路由、建立 VPN 或访问你的订阅。")
                }
            }
            .navigationTitle("微澜 · 验证")
            .frame(minWidth: 320)
        }
        .task { runChecks() }
    }

    private func runChecks() {
        guard !running else { return }
        running = true
        coreResult = "验证中"
        cipherResult = "验证中"
        Task {
            let result = await Task.detached {
                let status = VeluneProbePacketStack()
                return (status == 0 ? "公开接口启停通过" : "协议栈错误：\(status)", RuntimeProbe.run())
            }.value
            coreResult = result.0
            runtimeResult = result.1
            libraryResult = await LibraryProbe.run()
            configurationIssueResult = await ConfigurationIssueProbe.run()
            resourceResult = await ResourceProbe.run()
            attachmentResult = await LocalAttachmentPreparationProbe.run()
            preparationResult = await PreparationProbe.run()
            controlResult = await ControlProbe.run()
            journalResult = await SyncJournalProbe.run()
            transportResult = await CloudTransportProbe.run()
            bootstrapResult = await BootstrapKeychainProbe.run()
            pipelineResult = await LibrarySyncPipelineProbe.run()
            inboundResult = await LibraryInboundProbe.run()
            backupResult = await BackupProbe.run()
            keychainResult = KeychainProbe.run()
            do {
                let key = SymmetricKey(size: .bits256), keyID = UUID()
                let original = ProfileRevision(profileID: UUID(), yaml: Data("rules: []".utf8))
                let sealed = try ProfileCipher.seal(original, key: key, keyID: keyID)
                let restored = try ProfileCipher.open(sealed, key: key, keyID: keyID)
                cipherResult = restored == original ? "认证加密往返通过" : "恢复内容不一致"
            } catch {
                cipherResult = "加密验证失败"
            }
            let report = "Core: \(coreResult)\nRuntime: \(runtimeResult)\nLibrary: \(libraryResult)\nValidation: \(configurationIssueResult)\nResources: \(resourceResult)\nAttachments: \(attachmentResult)\nPreparation: \(preparationResult)\nControls: \(controlResult)\nRemoteApply: \(inboundResult)\nLibrarySync: \(pipelineResult)\nBootstrap: \(bootstrapResult)\nCloudTransport: \(transportResult)\nSyncJournal: \(journalResult)\nKeychain: \(keychainResult)\nCipher: \(cipherResult)\nBackup: \(backupResult)\n"
            if let directory = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first {
                do {
                    try report.write(to: directory.appendingPathComponent("probe-result.txt"), atomically: true, encoding: .utf8)
                } catch {
                    cipherResult += "；结果文件保存失败"
                }
            }
            running = false
        }
    }
}
