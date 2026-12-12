import SwiftUI

struct ProfileListView: View {
    @Bindable var model: VeluneAppModel

    var body: some View {
        List {
            if model.profiles.isEmpty {
                ContentUnavailableView("还没有配置", systemImage: "square.stack", description: Text("添加订阅或导入本地 YAML。"))
            }
            if !model.conflictRecoveries.isEmpty {
                Section {
                    NavigationLink { ConflictRecoveryListView(model: model) } label: {
                        Label("冲突恢复", systemImage: "doc.on.doc")
                    }.accessibilityIdentifier("open-conflict-recoveries")
                }
            }
            ForEach(model.profiles) { profile in
                NavigationLink {
                    ProfileDetailView(model: model, profile: profile)
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: profile.source == .subscription ? "arrow.down.document" : "doc.text")
                            .foregroundStyle(.secondary)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(profile.name).font(.headline)
                            HStack {
                                Text(profile.source == .subscription ? "订阅" : "本地")
                                Text(profile.updatedAt, style: .date)
                            }.font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if model.selectedID == profile.id {
                            Image(systemName: "checkmark.circle.fill").foregroundStyle(.tint).accessibilityLabel("已选中")
                        }
                    }.padding(.vertical, 4)
                }
                .accessibilityIdentifier("profile-row-" + profile.id.uuidString)
                .contextMenu {
                    Button("设为当前配置") { Task { await model.select(profile.id) } }
                    if profile.source == .subscription {
                        Button("更新订阅") { Task { await model.perform { _ = try await $0.updateSubscription(profile.id) } } }
                    }
                    Button("复制为本地配置") { Task { await model.perform { _ = try await $0.duplicateAsLocal(profile.id, name: profile.name + " 副本") } } }
                    Button("删除", role: .destructive) { Task { await model.remove([profile.id]) } }
                }
            }
            .onDelete { offsets in
                let ids = offsets.map { model.profiles[$0].id }
                Task { await model.remove(ids) }
            }
            .onMove { offsets, destination in
                var ids = model.profiles.map(\.id)
                ids.move(fromOffsets: offsets, toOffset: destination)
                Task { await model.perform { try await $0.reorder(ids) } }
            }
        }
        .disabled(model.isBusy)
        .navigationTitle("配置")
        .toolbar {
            #if os(iOS)
            EditButton()
            #endif
            Button("导入配置", systemImage: "plus") { model.importPresented = true }.accessibilityIdentifier("import-profile")
        }
    }
}

struct ProfileDetailView: View {
    @Bindable var model: VeluneAppModel
    let profile: ProfileRecord
    @State private var name = ""
    @State private var yaml = ""
    @State private var baseline = ""
    @State private var loadedRevision: UUID?
    @State private var saving = false
    private var dirty: Bool { yaml != baseline }

    var body: some View {
        Form {
            Section("配置资料") {
                TextField("名称", text: $name)
                Button("保存名称") { Task { await model.perform { try await $0.rename(profile.id, to: name) } } }
                    .disabled(name == current.name || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                Button(model.selectedID == profile.id ? "已设为当前配置" : "设为当前配置") { Task { await model.select(profile.id) } }
                    .disabled(model.selectedID == profile.id)
                if profile.source == .subscription {
                    Button("更新订阅") { Task { await model.perform { _ = try await $0.updateSubscription(profile.id) } } }
                    Button("复制为本地配置") { Task { await model.perform { _ = try await $0.duplicateAsLocal(profile.id, name: name + " 副本") } } }
                }
            }
            if let usage = current.usage {
                Section("订阅信息") {
                    if let used = usage.used { LabeledContent("已用流量", value: ByteCountFormatter.string(fromByteCount: Int64(clamping: used), countStyle: .binary)) }
                    if let total = usage.total { LabeledContent("总额度", value: ByteCountFormatter.string(fromByteCount: Int64(clamping: total), countStyle: .binary)) }
                    if let expiry = usage.expiresAt { LabeledContent("到期时间") { Text(expiry, style: .date) } }
                }
            }
            if let provider = model.resourceProvider {
                Section("资源准备") {
                    NavigationLink {
                        ProfileResourcesView(provider: provider, profile: current) { await model.resourcesUpdated(profile.id) }
                    } label: { Label("配置资源", systemImage: "shippingbox") }
                    .accessibilityIdentifier("profile-resources-link")
                }
            }
            Section(profile.source == .local ? "本地 YAML" : "原始 YAML") {
                if profile.source == .local {
                    TextEditor(text: $yaml)
                        .font(.system(.body, design: .monospaced))
                        .frame(minHeight: 240)
                        .autocorrectionDisabled()
                    Button("检查并保存") {
                        Task {
                            saving = true
                            if await model.perform({ _ = try await $0.editLocal(profile.id, content: Data(yaml.utf8), expectedRevisionID: loadedRevision) }) {
                                baseline = yaml
                                loadedRevision = current.revisionID
                            }
                            saving = false
                        }
                    }.disabled(!dirty || loadedRevision == nil)
                } else {
                    Text(yaml).font(.system(.footnote, design: .monospaced)).textSelection(.enabled)
                }
            }
        }
        .formStyle(.grouped)
        .disabled(model.isBusy)
        .navigationTitle(current.name)
        .task(id: current.revisionID) {
            guard !saving else { return }
            guard !dirty else {
                model.errorMessage = "配置已更新，尚未保存的文本已保留。请复制文本后重新打开配置。"
                return
            }
            name = current.name
            await model.perform {
                let content = try await $0.content(for: profile.id)
                yaml = String(decoding: content, as: UTF8.self)
                baseline = yaml
                loadedRevision = current.revisionID
            }
        }
    }

    private var current: ProfileRecord { model.profiles.first(where: { $0.id == profile.id }) ?? profile }
}
