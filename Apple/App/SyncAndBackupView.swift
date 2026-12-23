import SwiftUI

/// 统一合并「iCloud 同步」与「加密备份/恢复」入口，简化双端设置层级。
struct SyncAndBackupView: View {
    @Bindable var model: VeluneAppModel
    @State private var enrolling = false
    @State private var stopping = false

    private var controller: SyncSettingsController { model.sync }

    var body: some View {
        Form {
            if controller.isSynthetic {
                Section {
                    Label("本机同步流程测试，不访问 iCloud。", systemImage: "testtube.2")
                        .font(.footnote)
                }
            }

            Section {
                LabeledContent {
                    Text(SyncSettingsCopy.title(controller.state.phase))
                        .fontWeight(.medium)
                        .foregroundStyle(controller.state.phase == .enabled ? Color("VeluneAccent") : .secondary)
                } label: {
                    Label("同步状态", systemImage: "icloud")
                }
                .accessibilityIdentifier("sync-state")

                if controller.isBusy {
                    ProgressView("正在处理…")
                }
                if let issue = controller.state.issue {
                    Text(SyncSettingsCopy.message(issue))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                phaseActions
            } header: {
                Text("iCloud 云同步")
            }

            if controller.state.phase == .enabled {
                Section("同步进度") {
                    LabeledContent("待上传配置", value: max(controller.state.queued, controller.state.localPending).formatted())
                        .accessibilityIdentifier("sync-pending")
                    LabeledContent("待应用配置", value: controller.state.remotePending.formatted())
                    if controller.state.unmatchedReceipts > 0 {
                        LabeledContent("待核对回执", value: controller.state.unmatchedReceipts.formatted())
                    }
                    if controller.state.blocked > 0 {
                        LabeledContent("待处理版本冲突", value: controller.state.blocked.formatted())
                    }
                    ForEach(controller.state.collisions) { collision in
                        NavigationLink {
                            UploadCollisionView(controller: controller, summary: collision)
                        } label: {
                            Label("处理“\(collision.name)”的上传冲突", systemImage: "doc.on.doc")
                        }
                        .accessibilityIdentifier("sync-upload-collision-" + collision.id.uuidString)
                    }
                    if let date = controller.state.lastCheckedAt {
                        LabeledContent("最近检查") { Text(date.displayClock) }
                    }
                    if !controller.state.hasPendingWork && controller.state.lastCheckedAt != nil && controller.state.issue == nil {
                        Text("当前已保持最新，后续变更将由 iCloud 自动同步。")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .accessibilityIdentifier("sync-checked")
                    }
                    if let queueService = model.localQueueService {
                        NavigationLink {
                            LocalSyncQueueView(service: queueService)
                        } label: {
                            Label("查看同步记录", systemImage: "tray.full")
                        }
                        .accessibilityIdentifier("local-sync-records-link")
                    }
                }
            }

            Section {
                if let backupService = model.backupService {
                    NavigationLink {
                        BackupSettingsView(service: backupService, initialMethod: .export) {
                            await model.backupDidRestore()
                        }
                    } label: {
                        Label("导出加密备份", systemImage: "square.and.arrow.up")
                    }
                    .accessibilityIdentifier("backup-settings-link")

                    NavigationLink {
                        BackupSettingsView(service: backupService, initialMethod: .restore) {
                            await model.backupDidRestore()
                        }
                    } label: {
                        Label("从备份文件恢复", systemImage: "square.and.arrow.down")
                    }
                } else {
                    Label("正在载入备份功能…", systemImage: "externaldrive")
                        .foregroundStyle(.secondary)
                }
            } header: {
                Text("加密备份与恢复")
            } footer: {
                Text("可导出加密的 `.velunebackup` 文件跨设备迁移或离线保存；恢复时可按需直接加入当前 iCloud 同步空间。")
            }

            Section {
                DisclosureGroup("同步与备份说明") {
                    Text("配置名称、YAML 原文与订阅地址均经过端到端加密后在同一 iCloud 账号的设备间同步。")
                    Text("当前连接状态、运行节点、端口设置与云同步密钥仅保留在本机，收到更新不会自动中断当前连接。")
                        .foregroundStyle(.secondary)
                }
                .font(.footnote)
            }
        }
        .formStyle(.grouped)
        .navigationTitle("iCloud 同步与备份")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .sheet(isPresented: $enrolling) { SyncEnrollmentView(controller: controller) }
        .confirmationDialog("停止这台设备的同步？", isPresented: $stopping, titleVisibility: .visible) {
            Button("停止同步", role: .destructive) { Task { await controller.disable() } }
        } message: {
            Text("本机配置、云端资料和加密密钥都会保留。再次启用时可以继续加入原空间。")
        }
    }

    @ViewBuilder private var phaseActions: some View {
        switch controller.state.phase {
        case .unavailable:
            Text("当前构建尚未启用 iCloud 容器签名，可先使用下方「加密备份与恢复」完成跨设备迁移；启用 iCloud 能力重签后即可开启自动云同步。")
                .font(.footnote)
                .foregroundStyle(.secondary)
        case .disabled:
            Button("开启 iCloud 同步") { Task { await controller.inspect() } }
                .accessibilityIdentifier("sync-setup")
                .disabled(controller.isBusy)
        case .needsCreation:
            Text("此账号尚未建立同步空间，选择要同步的配置即可创建。")
                .font(.footnote)
                .foregroundStyle(.secondary)
            Button("选择配置并创建") { enrolling = true }
                .accessibilityIdentifier("sync-enroll")
                .disabled(controller.isBusy)
        case .waitingForKey:
            Text("云端资料已就绪，正在等待 iCloud 钥匙串同步加密密钥。请在已启用的设备上解锁并确认钥匙串同步。")
                .font(.footnote)
                .foregroundStyle(.secondary)
            Button("重新检查密钥") { Task { await controller.inspect() } }
                .disabled(controller.isBusy)
        case .readyToJoin:
            Button("选择配置并加入") { enrolling = true }
                .accessibilityIdentifier("sync-enroll")
                .disabled(controller.isBusy)
        case .enabled:
            Button("立即同步") { Task { await controller.synchronize() } }
                .accessibilityIdentifier("sync-now")
                .disabled(controller.isBusy)
            Button("管理加入的配置") { enrolling = true }
                .accessibilityIdentifier("sync-enroll")
                .disabled(controller.isBusy)
            if controller.state.issue != nil {
                Button("重新检查账号与密钥") { Task { await controller.inspect() } }
                    .disabled(controller.isBusy)
            }
        }
        if (controller.state.phase != .disabled && controller.state.phase != .unavailable) || controller.isBusy {
            Button(controller.isBusy ? "取消并停止同步" : "停止同步", role: .destructive) { stopping = true }
                .accessibilityIdentifier("sync-stop")
        }
    }
}
