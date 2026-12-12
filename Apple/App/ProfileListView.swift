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
