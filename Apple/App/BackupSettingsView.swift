import SwiftUI

enum BackupMethod: Hashable { case export, restore }

struct BackupSettingsView: View {
    @State private var controller: BackupController
    @State private var exportIDs = Set<UUID>()
    @State private var restoreIDs = Set<UUID>()
    @State private var exportPassword = ""
    @State private var confirmation = ""
    @State private var importPassword = ""
    @State private var selectedFile: URL?
    @State private var joinSync = false
    @State private var importing = false
    @State private var exporting = false
    @State private var document = BackupDocument(data: Data())
    @State private var savedExport = false
    @State private var method: BackupMethod
    @State private var fileError: (any Error)?
    @Environment(\.dismiss) private var dismiss
    init(service: BackupService, initialMethod: BackupMethod = .export, changed: @escaping @MainActor () async -> Void) {
        _controller = State(initialValue: BackupController(service: service, changed: changed))
        _method = State(initialValue: initialMethod)
    }
    var body: some View {
        Form {
            #if DEBUG && targetEnvironment(simulator)
            if SyntheticBackupFiles.enabled { syntheticControls }
            #endif
            if let error = controller.failure ?? fileError {
                Section { Text(BackupCopy.message(error)).foregroundStyle(.secondary).accessibilityIdentifier("backup-error") }
            }
            if controller.isBusy {
                Section {
                    ProgressView(BackupCopy.progress(controller.phase))
                    Button(controller.isStopping ? "正在取消…" : "取消操作") { Task { await controller.cancel() } }
                        .disabled(controller.isStopping).accessibilityIdentifier("backup-cancel")
                }
            }
            if let result = controller.result, controller.phase == .restored {
                Section {
                    Label("已恢复 \(result.profileIDs.count) 份配置", systemImage: "checkmark.circle")
                        .accessibilityIdentifier("backup-restored")
                    Text(result.joinedSync ? "已加入所选择的同步空间，后续由同步队列处理。" : "已添加为本机新配置，原有资料和当前选择保持不变。")
                    if !result.needsPreparation.isEmpty { Text("其中 \(result.needsPreparation.count) 份包含资源引用，连接前仍需准备或补齐资源。").foregroundStyle(.secondary) }
                    Button("完成") { dismiss() }
                }
            } else if let preview = controller.preview {
                restoreSections(preview)
            } else {
                Section {
                    Picker("操作", selection: $method) {
                        Text("备份").tag(BackupMethod.export)
                        Text("恢复").tag(BackupMethod.restore)
                    }.pickerStyle(.segmented).accessibilityIdentifier("backup-method")
                }.disabled(controller.isBusy)
                if method == .export { exportSections } else { importSections }
            }
        }
        .formStyle(.grouped)
        .backupFormKeyboardPolicy()
        .navigationTitle(controller.phase == .restored ? "恢复完成" : controller.preview == nil ? "备份与恢复" : "恢复预览")
        .toolbar {
            if controller.preview != nil {
                Button("重新选择") {
                    controller.clearSensitiveData(); selectedFile = nil; importPassword = ""; method = .restore
                    Task { await controller.loadSources() }
                }
                    .disabled(controller.isBusy)
            }
        }
        .task {
            await controller.loadSources(); exportIDs = Set(controller.profiles.map(\.id))
            if controller.profiles.isEmpty { method = .restore }
        }
        .onChange(of: controller.preview?.id) { _, _ in
            restoreIDs = Set(controller.preview?.profiles.map(\.profileID) ?? []); joinSync = false
        }
        .onChange(of: controller.phase) { _, phase in
            guard phase == .exportReady, let data = controller.encryptedExport else { return }
            #if DEBUG && targetEnvironment(simulator)
            if SyntheticBackupFiles.enabled {
                do { selectedFile = try SyntheticBackupFiles.writeExport(data); savedExport = true; controller.exportFinished() }
                catch { controller.exportFinished(error: error) }
                return
            }
            #endif
            document = BackupDocument(data: data); exporting = true
        }
        .onDisappear {
            exportPassword = ""; confirmation = ""; importPassword = ""
            Task { await controller.cancel(); controller.clearSensitiveData() }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.veluneBackup]) { outcome in
            do { selectFile(try outcome.get()) }
            catch { if (error as? CocoaError)?.code != .userCancelled { fileError = error } }
        }
        .fileExporter(isPresented: $exporting, document: document, contentTypes: [.veluneBackup],
                      defaultFilename: "Velune Backup " + Date().formatted(.iso8601.year().month().day().dateSeparator(.dash))) { outcome in
            switch outcome {
            case .success: savedExport = true; controller.exportFinished()
            case .failure(let error): controller.exportFinished(error: (error as? CocoaError)?.code == .userCancelled ? nil : error)
            }
            document = BackupDocument(data: Data())
        } onCancellation: {
            // 取消不会调用完成回调，单独释放待导出的密文和控制器状态。
            document = BackupDocument(data: Data()); controller.exportFinished()
        }
    }
    private var exportSections: some View {
        Group {
            Section {
                if controller.profiles.isEmpty { Text("还没有本机配置，可以先从备份恢复。").foregroundStyle(.secondary) }
                ForEach(controller.profiles) { profile in
                    Toggle(profile.name, isOn: selection(profile.id, in: $exportIDs))
                        .accessibilityIdentifier("backup-export-profile-" + profile.id.uuidString)
                }
            } header: { Text("要备份的配置") } footer: {
                Text("备份包含原始 YAML 与订阅地址。每次最多 \(BackupLimits.maximumProfiles) 份，内容较多时请分批备份。连接状态与云同步密钥保留在本机。")
            }.disabled(controller.isBusy)
            if !controller.profiles.isEmpty {
                Section {
                    SecureField("备份口令", text: $exportPassword).backupPasswordInput().accessibilityIdentifier("backup-export-password")
                    SecureField("再次输入口令", text: $confirmation).backupPasswordInput().accessibilityIdentifier("backup-export-confirmation")
                    if !confirmation.isEmpty && exportPassword != confirmation { Text("两次口令不一致。").foregroundStyle(.secondary) }
                    Button("生成加密备份") {
                        let password = exportPassword
                        Task {
                            savedExport = false
                            await controller.export(selecting: exportIDs, password: password)
                            exportPassword = ""; confirmation = ""
                        }
                    }.disabled(exportIDs.isEmpty || exportPassword.count < BackupLimits.minimumPasswordCharacters || exportPassword != confirmation)
                        .accessibilityIdentifier("backup-export")
                    if savedExport { Label("加密备份已保存", systemImage: "checkmark.circle").accessibilityIdentifier("backup-export-saved") }
                } header: { Text("加密并导出") } footer: {
                    Text("口令至少 12 个字符，请妥善保存。忘记口令后无法解密备份。")
                }.disabled(controller.isBusy)
            }
        }
    }
    private var importSections: some View {
        Section {
            Button("选择备份文件") { importing = true }.accessibilityIdentifier("backup-choose-file")
            if let selectedFile {
                Text(selectedFile.lastPathComponent).font(.footnote).foregroundStyle(.secondary)
                SecureField("备份文件的口令", text: $importPassword).backupPasswordInput().accessibilityIdentifier("backup-import-password")
                Button("解密并预览") {
                    let password = importPassword
                    Task { await controller.read(selectedFile, password: password); importPassword = "" }
                }.disabled(importPassword.isEmpty).accessibilityIdentifier("backup-read")
            }
        } header: { Text("从备份恢复") } footer: {
            Text("先解密并选择资料，再追加为新配置。不会覆盖已有配置或自动连接。")
        }.disabled(controller.isBusy)
    }
    @ViewBuilder private func restoreSections(_ archive: BackupArchive) -> some View {
        Section {
            Text("已解密 \(archive.profiles.count) 份配置").accessibilityIdentifier("backup-preview")
            Text("选择要追加的资料。每份都会使用新的标识，现有配置与连接状态保持不变。")
                .foregroundStyle(.secondary)
            ForEach(archive.profiles, id: \.profileID) { profile in
                Toggle(profile.name, isOn: selection(profile.profileID, in: $restoreIDs))
                    .accessibilityIdentifier("backup-restore-profile-" + profile.profileID.uuidString)
                DisclosureGroup("查看“\(profile.name)”的内容") {
                    Text(profile.source == .subscription ? "订阅配置" : "本地配置").foregroundStyle(.secondary)
                    Text(String(decoding: profile.yaml.prefix(64 * 1024), as: UTF8.self))
                        .font(.system(.footnote, design: .monospaced)).textSelection(.enabled)
                    if profile.yaml.count > 64 * 1024 { Text("此处显示前 64 KiB，恢复后可查看完整原文。").font(.footnote).foregroundStyle(.secondary) }
                }
            }
        }.disabled(controller.isBusy)
        Section {
            if controller.activeBinding != nil {
                Toggle("加入当前同步空间", isOn: $joinSync).accessibilityIdentifier("backup-join-sync")
            }
            Button("恢复选中的 \(restoreIDs.count) 份配置") {
                Task { await controller.restore(selecting: restoreIDs, joinCurrentSync: joinSync) }
            }.disabled(restoreIDs.isEmpty).accessibilityIdentifier("backup-restore")
        } footer: {
            Text("默认仅恢复到本机。恢复不刷新订阅，也不下载外部资源；连接前再完成资源准备。")
        }.disabled(controller.isBusy)
    }
    private func selectFile(_ url: URL) {
        controller.clearSensitiveData(); selectedFile = url; importPassword = ""; fileError = nil; method = .restore
    }
    private func selection(_ id: UUID, in values: Binding<Set<UUID>>) -> Binding<Bool> {
        Binding(get: { values.wrappedValue.contains(id) }, set: { enabled in
            if enabled { values.wrappedValue.insert(id) } else { values.wrappedValue.remove(id) }
        })
    }
    #if DEBUG && targetEnvironment(simulator)
    private var syntheticControls: some View {
        Section {
            Text("本机合成备份测试，不访问 iCloud 或建立隧道。").font(.footnote).foregroundStyle(.secondary)
            Button("选择合成备份") {
                do { selectFile(try SyntheticBackupFiles.fixture()) } catch { fileError = error }
            }.accessibilityIdentifier("backup-synthetic-file")
        }.disabled(controller.isBusy)
    }
    #endif
}

private extension View {
    @ViewBuilder func backupFormKeyboardPolicy() -> some View {
        #if os(iOS)
        self.scrollDismissesKeyboard(.interactively)
        #else
        self
        #endif
    }
    @ViewBuilder func backupPasswordInput() -> some View {
        #if os(iOS)
        self.textInputAutocapitalization(.never).autocorrectionDisabled()
        #else
        self
        #endif
    }
}
