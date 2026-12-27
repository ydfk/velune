import SwiftUI

struct RoutePanel: View {
    @Bindable var model: VeluneAppModel
    private var nodes: NodeController { model.nodes }
    private var prepared: PreparedProfile? {
        guard let profile = model.selected, let result = model.offlineCatalog.prepared,
              result.snapshot.profileID == profile.id, result.sourceRevisionID == profile.revisionID else { return nil }
        return result
    }
    private var pins: [String] {
        guard model.nodeCollection.profileID == model.nodeProfileID else { return [] }
        return model.nodeCollection.snapshot?.pins.map(\.name) ?? []
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .center) {
                Text("分流与代理").font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
                Spacer()
                Button("全部代理") { model.mainSection = .nodes }
                    .font(.subheadline)
                    .buttonStyle(.borderless)
                    .accessibilityIdentifier("all-nodes")
            }
            .padding(.horizontal, 4)
            VStack(spacing: 0) {
            if nodes.session != nil {
                if nodes.mode == .direct {
                    HStack(spacing: 10) {
                        Image(systemName: "arrow.right").foregroundStyle(.secondary)
                        Text("直连模式下流量不经过代理节点。").font(.callout).foregroundStyle(.secondary)
                        Spacer()
                    }.padding(.vertical, 14)
                } else if let group = primary(nodes.groups.filter { !$0.hidden }, global: nodes.mode == .global,
                                              name: \.name, manual: \.selectable) {
                    NavigationLink {
                        GroupMembersView(controller: nodes, collection: model.nodeCollection, initialGroup: group,
                                         synthetic: model.isSyntheticNodeSession)
                    } label: {
                        route("当前代理", detail: group.selected.isEmpty ? group.name : group.selected,
                              subtitle: group.selected.isEmpty ? group.typeTitle : group.name)
                    }.accessibilityIdentifier("overview-group")
                } else {
                    browse
                }
                Divider()
                if let current = nodes.mode {
                    Picker("分流模式", selection: Binding(get: { current }, set: { value in
                        Task { await nodes.setMode(value) }
                    })) {
                        ForEach(ProxyMode.allCases, id: \.self) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .padding(.vertical, 12)
                    .disabled(nodes.mutating || nodes.loading)
                    .accessibilityIdentifier("overview-mode")
                } else if nodes.loading {
                    ProgressView("正在读取模式").padding(.vertical, 12)
                }
                if let notice = nodes.failure ?? nodes.persistenceNotice {
                    Text(notice).font(.footnote).foregroundStyle(.secondary).padding(.bottom, 10)
                }
            } else if let prepared, let catalog = prepared.catalog {
                let selection = model.preselection
                let ready = selection.profileID == prepared.snapshot.profileID && !selection.stale
                let queuedMode = ready ? selection.pending?.mode : nil
                let lastMode = ready ? selection.preferences?.mode : nil
                let mode = queuedMode ?? lastMode ?? ProxyMode(rawValue: catalog.mode) ?? .rule
                if mode == .direct {
                    HStack(spacing: 10) {
                        Image(systemName: "arrow.right").foregroundStyle(.secondary)
                        Text("直连模式下流量不经过代理节点。").font(.callout).foregroundStyle(.secondary)
                        Spacer()
                    }.padding(.vertical, 14)
                } else if let group = primary(catalog.groups.filter { !$0.hidden }, global: mode == .global,
                                              name: \.name, manual: \.selectable) {
                    let queued = ready ? selection.pending?.selections[group.name]?.node : nil
                    let previous = ready ? selection.preferences?.choices[group.name] : nil
                    let recent = group.members.first { $0.name == previous }?.name
                    NavigationLink {
                        OfflineCatalogGroupView(prepared: prepared, group: group, collection: model.nodeCollection,
                                                preselection: model.preselection)
                    } label: {
                        route("当前代理", detail: queued ?? recent ?? group.defaultSelection,
                              subtitle: "\(group.name) · " + (queued != nil ? "已预选" : recent != nil ? "上次使用" : "配置默认"))
                    }.accessibilityIdentifier("overview-offline-group")
                } else {
                    browse
                }
                offlineModePicker(prepared: prepared, fallbackMode: ProxyMode(rawValue: catalog.mode) ?? .rule)
            } else if let prepared {
                browse
                offlineModePicker(prepared: prepared, fallbackMode: .rule)
            } else if model.offlineCatalog.loading {
                ProgressView("正在读取节点目录").padding(.vertical, 14)
            } else {
                browse
            }
        }
        .panelStyle()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func offlineModePicker(prepared: PreparedProfile, fallbackMode: ProxyMode) -> some View {
        let selection = model.preselection
        let ready = selection.profileID == prepared.snapshot.profileID && !selection.stale
        let queuedMode = ready ? selection.pending?.mode : nil
        let lastMode = ready ? selection.preferences?.mode : nil
        let mode = queuedMode ?? lastMode ?? fallbackMode
        Divider()
        Picker("预选分流模式", selection: Binding(get: { mode }, set: { value in
            Task { await selection.queueMode(value) }
        })) {
            ForEach(ProxyMode.allCases, id: \.self) { Text($0.title).tag($0) }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .padding(.vertical, 12)
        .disabled(!ready || !selection.canQueue || model.isBusy)
        .accessibilityIdentifier("preselect-mode")
        if selection.stale {
            Text("配置已更新，请到节点页清除旧预选。").font(.footnote).foregroundStyle(.secondary).padding(.bottom, 10)
        } else if let failure = selection.failure {
            Text(failure).font(.footnote).foregroundStyle(.secondary).padding(.bottom, 10)
        }
    }

    private func primary<Item>(_ groups: [Item], global: Bool, name: KeyPath<Item, String>, manual: KeyPath<Item, Bool>) -> Item? {
        if global { return groups.first { $0[keyPath: name] == "GLOBAL" } }
        for pin in pins {
            if let match = groups.first(where: { $0[keyPath: name] == pin && $0[keyPath: manual] }) { return match }
        }
        let routes = groups.filter { $0[keyPath: name] != "GLOBAL" }
        return routes.first { $0[keyPath: manual] } ?? routes.first ?? groups.first
    }

    private var browse: some View {
        Button { model.mainSection = .nodes } label: { PanelRow("查看策略组", symbol: "network") }
    }

    private func route(_ label: String, detail: String, subtitle: String) -> some View {
        HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(label).font(.caption).foregroundStyle(.secondary)
                Text(detail.isEmpty ? subtitle : detail).font(.headline).lineLimit(2)
                if !detail.isEmpty {
                    Text(subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Image(systemName: "chevron.right").font(.caption.bold()).foregroundStyle(.tertiary)
        }
        .multilineTextAlignment(.leading)
        .padding(.vertical, 10)
        .frame(minHeight: 44)
        .contentShape(Rectangle())
    }
}
