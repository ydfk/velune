import AppIntents
import SwiftUI
import WidgetKit

/// 微澜 iOS 26+ 系统小组件与控制中心快捷控制入口。
@main
struct VeluneWidgetBundle: WidgetBundle {
    var body: some Widget {
        VeluneStatusWidget()
        VeluneToggleControl()
    }
}

struct VeluneStatusEntry: TimelineEntry {
    let date: Date
    let snapshot: VeluneWidgetSnapshot
}

struct VeluneStatusProvider: TimelineProvider {
    func placeholder(in context: Context) -> VeluneStatusEntry {
        VeluneStatusEntry(date: .now, snapshot: .placeholder)
    }

    func getSnapshot(in context: Context, completion: @escaping (VeluneStatusEntry) -> Void) {
        let current = VeluneWidgetStore.loadShared() ?? .placeholder
        completion(VeluneStatusEntry(date: .now, snapshot: current))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<VeluneStatusEntry>) -> Void) {
        let current = VeluneWidgetStore.loadShared() ?? .placeholder
        let entry = VeluneStatusEntry(date: .now, snapshot: current)
        // 主要依赖主应用和隧道扩展主动 reloadAllTimelines；此处保留 15 分钟兜底刷新。
        let next = Calendar.current.date(byAdding: .minute, value: 15, to: .now) ?? .now.addingTimeInterval(900)
        completion(Timeline(entries: [entry], policy: .after(next)))
    }
}

struct VeluneStatusWidget: Widget {
    let kind: String = "VeluneStatusWidget"

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: kind, provider: VeluneStatusProvider()) { entry in
            VeluneStatusWidgetView(snapshot: entry.snapshot)
                .containerBackground(.fill.tertiary, for: .widget)
        }
        .configurationDisplayName("微澜状态")
        .description("查看连接状态、当前配置与代理，并一键开关或进入切换。")
        .supportedFamilies([.systemSmall, .systemMedium, .accessoryRectangular])
    }
}

private struct VeluneStatusWidgetView: View {
    let snapshot: VeluneWidgetSnapshot
    @Environment(\.widgetFamily) private var family

    private var accentColor: Color {
        snapshot.isConnected ? Color("VeluneAccent") : .secondary
    }

    private var statusSymbol: String {
        switch snapshot.phase {
        case "connected": return "checkmark.shield.fill"
        case "connecting", "disconnecting": return "arrow.triangle.2.circlepath.circle.fill"
        case "failed": return "exclamationmark.triangle.fill"
        default: return "water.waves"
        }
    }

    private var statusColor: Color {
        switch snapshot.phase {
        case "connected": return Color("VeluneAccent")
        case "failed", "connecting", "disconnecting": return .orange
        default: return .secondary
        }
    }

    private var actionTitle: String {
        if snapshot.isDisconnecting { return "断开中" }
        if snapshot.isConnecting { return "取消" }
        return snapshot.isConnected ? "断开" : "连接"
    }

    private var actionBackground: Color {
        if snapshot.showsDisconnectAction { return .red }
        if snapshot.isDisconnecting { return .orange.opacity(0.75) }
        return Color("VeluneAccent")
    }

    var body: some View {
        switch family {
        case .systemSmall:
            smallView
                .widgetURL(URL(string: "velune://overview")!)
        case .systemMedium:
            mediumView
                .widgetURL(URL(string: "velune://overview")!)
        case .accessoryRectangular:
            accessoryRectangularView
                .widgetURL(URL(string: "velune://overview")!)
        default:
            smallView
                .widgetURL(URL(string: "velune://overview")!)
        }
    }

    private var smallView: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: statusSymbol)
                    .font(.headline)
                    .foregroundStyle(statusColor)
                Spacer(minLength: 4)
                Text(snapshot.modeTitle)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(.quaternary, in: Capsule())
            }

            Spacer(minLength: 2)

            Text(snapshot.statusTitle)
                .font(.headline.weight(.semibold))
                .foregroundStyle(snapshot.isConnected ? .primary : .secondary)
                .lineLimit(1)

            Text(snapshot.primaryNode ?? snapshot.profileName ?? "未选择配置")
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)

            actionButton(font: .caption.weight(.semibold), minHeight: 28, cornerRadius: 9)
                .padding(.top, 2)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
    }

    private var mediumView: some View {
        HStack(spacing: 14) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Image(systemName: statusSymbol)
                        .font(.title3)
                        .foregroundStyle(statusColor)
                    Text(snapshot.statusTitle)
                        .font(.headline.weight(.semibold))
                        .lineLimit(1)
                }

                if let profileName = snapshot.profileName, !profileName.isEmpty {
                    Text(profileName)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer(minLength: 2)

                HStack(spacing: 6) {
                    Text(snapshot.modeTitle)
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(accentColor.opacity(0.14), in: Capsule())
                        .foregroundStyle(accentColor)

                    if let node = snapshot.primaryNode, !node.isEmpty {
                        Text(node)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            VStack(spacing: 8) {
                actionButton(font: .subheadline.weight(.semibold), minHeight: 36, cornerRadius: 12)

                Link(destination: URL(string: "velune://proxies")!) {
                    Label("切换代理", systemImage: "network")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.primary)
                        .frame(maxWidth: .infinity, minHeight: 32)
                        .background(.quaternary, in: .rect(cornerRadius: 10, style: .continuous))
                }
            }
            .frame(width: 112)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func actionButton(font: Font, minHeight: CGFloat, cornerRadius: CGFloat) -> some View {
        if snapshot.showsDisconnectAction || snapshot.isDisconnecting {
            Button(intent: DisconnectVeluneIntent()) {
                actionButtonLabel(font: font, minHeight: minHeight, cornerRadius: cornerRadius)
            }
            .buttonStyle(.plain)
        } else {
            Button(intent: ConnectVeluneIntent()) {
                actionButtonLabel(font: font, minHeight: minHeight, cornerRadius: cornerRadius)
            }
            .buttonStyle(.plain)
        }
    }

    private func actionButtonLabel(font: Font, minHeight: CGFloat, cornerRadius: CGFloat) -> some View {
        Label(actionTitle, systemImage: "power")
            .font(font)
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity, minHeight: minHeight)
            .background(actionBackground, in: .rect(cornerRadius: cornerRadius, style: .continuous))
            .contentShape(.rect(cornerRadius: cornerRadius, style: .continuous))
    }

    private var accessoryRectangularView: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 4) {
                Image(systemName: statusSymbol)
                Text("微澜 · \(snapshot.statusTitle)")
                    .font(.headline)
                    .lineLimit(1)
            }
            Text("\(snapshot.modeTitle) · \(snapshot.primaryNode ?? snapshot.profileName ?? "未连接")")
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct VeluneToggleControl: ControlWidget {
    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: "VeluneToggleControl") {
            ControlWidgetButton(action: OpenVeluneToggleIntent()) {
                Label("微澜开关", systemImage: "power.circle.fill")
            }
        }
        .displayName("微澜开关")
        .description("一键打开微澜并切换代理连接状态。")
    }
}
