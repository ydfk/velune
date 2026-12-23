#if os(macOS)
import SwiftUI

/// macOS 桌面端连接列表：高密度表格视图，完整展示命中规则与策略链路，并高亮搜索命中文本。
struct MacConnectionsView: View {
    @Bindable var controller: ConnectionController
    let simulationNotice: String?

    @Environment(VeluneAppModel.self) private var model
    @Environment(\.scenePhase) private var scenePhase
    @State private var query = ""
    @State private var automatic = true
    @State private var visible = false
    @State private var selectedConnection: CoreConnection?

    private struct LoadKey: Hashable {
        let session: UUID?
        let revision: UUID?
        let query: String
        let visible: Bool
        let active: Bool
    }

    var body: some View {
        VStack(spacing: 0) {
            if let simulationNotice {
                HStack {
                    Text(simulationNotice).font(.caption).foregroundStyle(.secondary)
                    Spacer()
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 6)
                .background(.bar)
            }

            if controller.session == nil {
                ContentUnavailableView(
                    "尚未连接",
                    systemImage: "arrow.left.arrow.right",
                    description: Text("连接代理后即可实时查看活跃连接、命中规则与完整代理链路。")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                toolbarStrip
                Divider()
                tableHeader
                Divider()
                listBody
            }
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .navigationTitle("连接")
        .onAppear { visible = true }
        .onDisappear { visible = false; controller.suspend() }
        .task(id: LoadKey(session: controller.session?.sessionID, revision: controller.session?.identity?.revisionID,
                          query: query, visible: visible, active: scenePhase == .active)) {
            guard visible, scenePhase == .active, controller.session != nil else { return }
            do { try await Task.sleep(for: .milliseconds(220)) } catch { return }
            await controller.reload(query: query)
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
                if automatic && !controller.loading && !controller.mutating {
                    await controller.reload(query: query)
                }
            }
        }
        .sheet(item: $selectedConnection) { item in
            if let session = controller.session {
                NavigationStack {
                    ConnectionDetailView(controller: controller, item: item, session: session)
                        .toolbar {
                            ToolbarItem(placement: .cancellationAction) {
                                Button("关闭") { selectedConnection = nil }
                            }
                        }
                }
                .frame(minWidth: 500, minHeight: 400)
            }
        }
    }

    private var toolbarStrip: some View {
        HStack(spacing: 12) {
            TextField("搜索域名、IP、规则或代理链路…", text: $query)
                .textFieldStyle(.roundedBorder)
                .frame(minWidth: 200, maxWidth: 320)

            Toggle("自动刷新", isOn: $automatic)
                .controlSize(.small)
                .accessibilityIdentifier("connections-auto")

            Spacer(minLength: 8)

            if let page = controller.page {
                statChip(title: "活跃", value: page.activeTotal.formatted())
                if !query.isEmpty {
                    statChip(title: "匹配", value: page.total.formatted())
                }
                statChip(title: "累计 ↓", value: page.download.formatted(.byteCount(style: .file)))
                statChip(title: "累计 ↑", value: page.upload.formatted(.byteCount(style: .file)))
            }

            if model.tunnel.canDisconnect {
                statChip(title: "↓", value: model.trafficMonitor.currentDownRate.formatted(.byteCount(style: .file)) + "/s")
                statChip(title: "↑", value: model.trafficMonitor.currentUpRate.formatted(.byteCount(style: .file)) + "/s")
            }

            Button {
                Task { await controller.reload(query: query) }
            } label: {
                Image(systemName: "arrow.clockwise")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(controller.loading || controller.mutating)
            .accessibilityIdentifier("connections-refresh")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.bar)
    }

    private func statChip(title: String, value: String) -> some View {
        HStack(spacing: 3) {
            Text(title).font(.caption2).foregroundStyle(.secondary)
            Text(value).font(.caption.monospacedDigit().weight(.medium))
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 3)
        .background(.primary.opacity(0.05), in: Capsule())
    }

    private var tableHeader: some View {
        HStack(spacing: 10) {
            Text("目标地址 / 来源").frame(minWidth: 200, maxWidth: .infinity, alignment: .leading)
            Text("命中规则").frame(width: 210, alignment: .leading)
            Text("代理链路").frame(width: 220, alignment: .leading)
            Text("↓ / ↑").frame(width: 120, alignment: .trailing)
            Text("时长").frame(width: 56, alignment: .trailing)
            Text("操作").frame(width: 44, alignment: .center)
        }
        .font(.caption.weight(.semibold))
        .foregroundStyle(.secondary)
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.6))
    }

    @ViewBuilder
    private var listBody: some View {
        if let failure = controller.failure {
            HStack {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                Text(failure).font(.callout).foregroundStyle(.secondary)
                Spacer()
            }
            .padding(12)
        }
        if controller.loading && controller.page == nil {
            ProgressView("正在读取活跃连接…")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if controller.items.isEmpty, controller.failure == nil, controller.page != nil {
            ContentUnavailableView(
                query.isEmpty ? "当前没有活跃连接" : "没有匹配的连接",
                systemImage: "arrow.left.arrow.right",
                description: Text(query.isEmpty ? "产生网络请求后将自动显示。" : "尝试其他域名、规则或策略名称。")
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(controller.items) { item in
                        connectionRow(item)
                        Divider()
                    }
                    if controller.page?.nextCursor != nil {
                        Button("继续加载") {
                            automatic = false
                            Task { await controller.loadMore() }
                        }
                        .buttonStyle(.bordered)
                        .disabled(controller.loading)
                        .padding(.vertical, 12)
                        .accessibilityIdentifier("connections-more")
                    }
                }
            }
        }
    }

    private func connectionRow(_ item: CoreConnection) -> some View {
        let ruleDisplay = item.rule.isEmpty ? "规则未提供" : item.rule
        let chainDisplay = item.chains.isEmpty ? "未提供" : item.chains.reversed().joined(separator: " → ")
        return HStack(spacing: 10) {
            Button {
                selectedConnection = item
            } label: {
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 5) {
                            Text(item.network.uppercased())
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 4)
                                .padding(.vertical, 1)
                                .background(.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                            HighlightedText(
                                text: item.destination.isEmpty ? "目标未提供" : item.destination,
                                query: query,
                                highlightColor: Color("VeluneAccent")
                            )
                            .font(.callout.weight(.medium))
                            .lineLimit(1)
                            .truncationMode(.middle)
                        }
                        if !item.source.isEmpty {
                            HighlightedText(text: item.source, query: query, highlightColor: Color("VeluneAccent"))
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                    .frame(minWidth: 200, maxWidth: .infinity, alignment: .leading)

                    VStack(alignment: .leading, spacing: 2) {
                        HighlightedText(text: ruleDisplay, query: query, highlightColor: Color("VeluneAccent"))
                            .font(.caption.weight(.medium))
                            .lineLimit(1)
                        if !item.rulePayload.isEmpty {
                            HighlightedText(text: item.rulePayload, query: query, highlightColor: Color("VeluneAccent"))
                                .font(.caption2.monospaced())
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                    }
                    .frame(width: 210, alignment: .leading)

                    HighlightedText(text: chainDisplay, query: query, highlightColor: Color("VeluneAccent"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .frame(width: 220, alignment: .leading)

                    VStack(alignment: .trailing, spacing: 2) {
                        Text("↓ \(item.download.formatted(.byteCount(style: .file)))")
                            .font(.caption.monospacedDigit())
                        Text("↑ \(item.upload.formatted(.byteCount(style: .file)))")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    .frame(width: 120, alignment: .trailing)

                    Text(durationText(startedAtMilliseconds: item.startedAtMilliseconds))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .frame(width: 56, alignment: .trailing)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Button {
                if let session = controller.session {
                    Task { _ = await controller.close(item.id, expectedSession: session) }
                }
            } label: {
                Image(systemName: "xmark.circle")
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .frame(width: 44, alignment: .center)
            .disabled(controller.mutating)
            .help("断开此连接")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .accessibilityIdentifier("connection-" + item.id)
    }

    private func durationText(startedAtMilliseconds: Int64) -> String {
        let elapsed = max(0, Int(Date().timeIntervalSince1970 - Double(startedAtMilliseconds) / 1000))
        if elapsed < 60 { return "\(elapsed)s" }
        if elapsed < 3600 { return "\(elapsed / 60)m" }
        return "\(elapsed / 3600)h"
    }
}
#endif
