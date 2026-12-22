import SwiftUI

struct SyncSettingsView: View {
    @Bindable var controller: SyncSettingsController
    @State private var enrolling = false
    @State private var stopping = false
    var body: some View {
        Form {
            if controller.isSynthetic {
                Section { Label("本机同步流程测试，不访问 iCloud。", systemImage: "testtube.2").font(.footnote) }
            }
            Section {
                LabeledContent {
                    Text(SyncSettingsCopy.title(controller.state.phase)).fontWeight(.medium)
                } label: { Label("iCloud 同步", systemImage: "icloud") }
                    .accessibilityIdentifier("sync-state")
                if controller.isBusy { ProgressView("正在处理…") }
                if let issue = controller.state.issue { Text(SyncSettingsCopy.message(issue)).foregroundStyle(.secondary) }
                phaseActions
            }
            if controller.state.phase == .enabled {
                Section("同步进度") {
                    LabeledContent("待上传配置", value: max(controller.state.queued, controller.state.localPending).formatted())
                        .accessibilityIdentifier("sync-pending")
                    LabeledContent("待应用配置", value: controller.state.remotePending.formatted())
                    if controller.state.unmatchedReceipts > 0 { LabeledContent("待核对回执", value: controller.state.unmatchedReceipts.formatted()) }
                    if controller.state.blocked > 0 { LabeledContent("待处理版本冲突", value: controller.state.blocked.formatted()) }
                    ForEach(controller.state.collisions) { collision in
                        NavigationLink { UploadCollisionView(controller: controller, summary: collision) } label: {
                            Label("处理“\(collision.name)”的上传冲突", systemImage: "doc.on.doc")
                        }.accessibilityIdentifier("sync-upload-collision-" + collision.id.uuidString)
                    }
                    if let date = controller.state.lastCheckedAt { LabeledContent("最近检查") { Text(date.displayClock) } }
                    if !controller.state.hasPendingWork && controller.state.lastCheckedAt != nil && controller.state.issue == nil {
                        Text("本次检查没有待处理资料。后续变化由 iCloud 调度。")
                            .font(.footnote).foregroundStyle(.secondary).accessibilityIdentifier("sync-checked")
                    }
                }
            }
            Section {
                DisclosureGroup("同步哪些内容？") {
                    Text("配置名称、YAML、订阅地址和收藏会经过加密，在同一 iCloud 账号的设备间同步。")
                    Text("连接开关、当前配置、运行节点和测速保留在各设备。收到更新不会自动重启连接。")
                        .foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
        .navigationTitle("iCloud 同步")
        .sheet(isPresented: $enrolling) { SyncEnrollmentView(controller: controller) }
        .confirmationDialog("停止这台设备的同步？", isPresented: $stopping, titleVisibility: .visible) {
            Button("停止同步", role: .destructive) { Task { await controller.disable() } }
        } message: { Text("本机配置、云端资料和加密密钥都会保留。再次启用时可以继续加入原空间。") }
    }
    @ViewBuilder private var phaseActions: some View {
        switch controller.state.phase {
        case .unavailable:
            Text("此版本尚未开通 iCloud 能力，配置仍保存在本机。")
                .font(.footnote).foregroundStyle(.secondary)
        case .disabled:
            Button("设置 iCloud 同步") { Task { await controller.inspect() } }
                .accessibilityIdentifier("sync-setup").disabled(controller.isBusy)
        case .needsCreation:
            Text("这个账号尚未建立同步空间。选择要加入的配置后，即可开始。")
                .font(.footnote).foregroundStyle(.secondary)
            Button("选择配置并创建") { enrolling = true }.accessibilityIdentifier("sync-enroll").disabled(controller.isBusy)
        case .waitingForKey:
            Text("资料已存在，正在等待 iCloud 钥匙串中的加密密钥。请在另一台已启用的设备上确认钥匙串同步。")
                .font(.footnote).foregroundStyle(.secondary)
            Button("重新检查密钥") { Task { await controller.inspect() } }.disabled(controller.isBusy)
        case .readyToJoin:
            Button("选择配置并加入") { enrolling = true }.accessibilityIdentifier("sync-enroll").disabled(controller.isBusy)
        case .enabled:
            Button("立即同步") { Task { await controller.synchronize() } }
                .accessibilityIdentifier("sync-now").disabled(controller.isBusy)
            Button("管理加入的配置") { enrolling = true }.accessibilityIdentifier("sync-enroll").disabled(controller.isBusy)
            if controller.state.issue != nil {
                Button("重新检查账号与密钥") { Task { await controller.inspect() } }.disabled(controller.isBusy)
            }
        }
        if controller.state.phase != .disabled && controller.state.phase != .unavailable || controller.isBusy {
            Button(controller.isBusy ? "取消并停止同步" : "停止同步", role: .destructive) { stopping = true }
                .accessibilityIdentifier("sync-stop")
        }
    }
}

private struct SyncEnrollmentView: View {
    @Bindable var controller: SyncSettingsController
    @Environment(\.dismiss) private var dismiss
    @State private var selected = Set<UUID>()
    private var creating: Bool { controller.state.phase == .needsCreation }
    var body: some View {
        NavigationStack {
            Form {
                Section {
                    if controller.state.profiles.isEmpty { Text("本机还没有配置。可以先启用，仅接收其他设备的资料。") }
                    ForEach(controller.state.profiles) { profile in
                        switch profile.kind {
                        case .available:
                            Toggle(profile.name, isOn: Binding(get: { selected.contains(profile.id) }, set: { value in
                                if value { selected.insert(profile.id) } else { selected.remove(profile.id) }
                            })).accessibilityIdentifier("sync-profile-" + profile.id.uuidString)
                        case .joined: LabeledContent(profile.name, value: "已加入")
                        case .otherSpace:
                            VStack(alignment: .leading) {
                                Text(profile.name)
                                Text("属于另一同步空间；复制为新配置后可以加入。")
                                    .font(.footnote).foregroundStyle(.secondary)
                            }
                        }
                    }
                } header: { Text("加入这次同步的配置") } footer: {
                    Text("未选择的本机配置不会上传。也可以不选配置，仅接收其他设备的资料。启用后新导入的配置会加入当前空间。")
                }
                if let issue = controller.state.issue { Section { Text(SyncSettingsCopy.message(issue)).foregroundStyle(.secondary) } }
            }
            .formStyle(.grouped)
            .navigationTitle("选择配置")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(controller.isBusy ? "取消并停止" : "取消") {
                        Task {
                            if controller.isBusy { await controller.disable() }
                            dismiss()
                        }
                    }.disabled(controller.isStopping)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(creating ? "创建并启用" : "加入同步") {
                        Task {
                            if creating { await controller.create(enrolling: Array(selected)) }
                            else { await controller.join(enrolling: Array(selected)) }
                            if controller.state.phase == .enabled && controller.state.issue == nil { dismiss() }
                        }
                    }.accessibilityIdentifier("sync-enroll-confirm").disabled(controller.isBusy)
                }
            }
        }
        .interactiveDismissDisabled(controller.isBusy)
        #if os(macOS)
        .frame(minWidth: 480, minHeight: 420)
        #endif
    }
}

enum SyncSettingsCopy {
    static func title(_ phase: SyncManagementPhase) -> String {
        switch phase {
        case .disabled: "已关闭"
        case .unavailable: "尚未可用"
        case .needsCreation: "等待创建空间"
        case .waitingForKey: "等待加密密钥"
        case .readyToJoin: "可以加入"
        case .enabled: "已启用"
        }
    }
    static func message(_ issue: SyncManagementIssue) -> String {
        switch issue {
        case .unavailable: "此版本尚未开通 iCloud 能力。"
        case .busy: "上一次操作尚未结束，请稍候。"
        case .stalePreview: "资料或待处理版本已变化。请重新读取预览后再确认恢复。"
        case .accountUnavailable: "iCloud 账号暂不可用，请检查系统中的登录状态。"
        case .accountChanged: "iCloud 账号已变化。同步已停止，请重新检查后选择要加入的配置。"
        case .spaceMissing: "原同步空间暂不可用。已保留本机资料，请先检查账号与云端状态。"
        case .keyUnavailable: "无法读取加密密钥，请解锁设备并检查 iCloud 钥匙串。"
        case .keyMismatch: "加密密钥与同步空间不匹配，原资料已保留。请先在原设备检查同步状态。"
        case .invalidData: "部分同步资料未通过检查，已保留最近有效配置。"
        case .legacyData: "旧实验版本的同步资料需要迁移，原资料与待办已保留。"
        case .storage: "本机同步数据暂无法保存，请检查可用空间后重试。"
        case .network: "同步尚未完成，请检查网络后重试。"
        case .quota: "iCloud 存储空间不足，本机配置和待上传修改已保留。"
        case .conflict: "有版本冲突待处理，双方内容已保留。"
        case .queueFull: "同步队列已满，修改已保留。请先处理待上传资料后重试。"
        }
    }
}
