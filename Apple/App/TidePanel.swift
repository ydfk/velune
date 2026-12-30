import SwiftUI

struct TidePanel: View {
    @Bindable var model: VeluneAppModel
    @Environment(\.dynamicTypeSize) private var size
    private var firstRun: Bool { model.profiles.isEmpty && model.nodes.session == nil && !model.tunnel.canDisconnect }

    var body: some View {
        let layout = size.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 12))
            : AnyLayout(HStackLayout(spacing: 12))
        layout {
            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .center, spacing: 8) {
                    Image(systemName: statusSymbol)
                        .foregroundStyle(statusColor)
                        .accessibilityHidden(true)
                    Text(primaryStatusTitle)
                        .font(.title3.weight(.semibold))
                        .fixedSize(horizontal: false, vertical: true)
                        .contentTransition(.opacity)
                }
                if let subtitle = statusSubtitle {
                    Text(subtitle)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("overview-profile-summary")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if firstRun {
                Button("添加配置", systemImage: "plus") { model.presentImport() }
                    .buttonStyle(.glassProminent)
                    .tint(Color("VeluneAccent"))
                    .accessibilityIdentifier("overview-connect")
            } else {
                #if os(macOS)
                HStack(spacing: 10) {
                    if let progress = model.preparationProgress {
                        ProgressView().controlSize(.small)
                        Text(progress.title).font(.caption).foregroundStyle(.secondary)
                    }
                    Button {
                        handlePrimaryTap()
                    } label: {
                        Label(actionTitle, systemImage: actionSymbol)
                            .font(.headline)
                            .padding(.horizontal, 4)
                    }
                    .buttonStyle(.glassProminent)
                    .tint(buttonTint)
                    .disabled(!canTapPrimary)
                    .accessibilityIdentifier("overview-connect")
                }
                #else
                Button {
                    handlePrimaryTap()
                } label: {
                    Label(actionTitle, systemImage: actionSymbol)
                        .font(.headline)
                        .padding(.vertical, 2)
                }
                .buttonStyle(.glassProminent)
                .tint(buttonTint)
                .disabled(!canTapPrimary)
                .accessibilityIdentifier("overview-connect")
                #endif
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity)
        .background(.background, in: .rect(cornerRadius: 16, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(.primary.opacity(0.08))
                .allowsHitTesting(false)
        }
    }

    private var needsInitialPreparation: Bool {
        guard !model.tunnel.canDisconnect, let readiness = model.selectedReadiness else { return false }
        return !readiness.isConnectable
    }

    private var canTapPrimary: Bool {
        if model.tunnel.phase == .disconnecting { return false }
        if model.tunnel.canDisconnect { return true }
        return model.selected != nil && model.tunnel.canConnect && !model.isBusy && !model.preselection.saving
    }

    private func handlePrimaryTap() {
        if model.tunnel.canDisconnect {
            model.changeTunnel(enabled: false)
        } else {
            model.changeTunnel(enabled: true)
        }
    }

    private var actionTitle: String {
        switch model.tunnel.phase {
        case .preparing, .starting, .connecting, .verifying: return "取消"
        case .disconnecting: return "断开中"
        default:
            if model.tunnel.canDisconnect { return "断开" }
            if needsInitialPreparation { return "准备并连接" }
            return "连接"
        }
    }

    private var actionSymbol: String {
        switch model.tunnel.phase {
        case .preparing, .starting, .connecting, .verifying: return "xmark"
        case .disconnecting: return "hourglass"
        default: return model.tunnel.canDisconnect ? "power" : "power"
        }
    }

    private var buttonTint: Color {
        if model.tunnel.phase == .disconnecting {
            return .secondary
        }
        if model.tunnel.canDisconnect && model.tunnel.phase == .connected {
            return .red
        }
        if model.tunnel.canDisconnect {
            return .orange
        }
        return Color("VeluneAccent")
    }

    private var statusSymbol: String {
        if model.isSyntheticNodeSession && model.nodes.session != nil { return "checkmark.circle.fill" }
        switch model.tunnel.phase {
        case .connected: return "checkmark.circle.fill"
        case .preparing, .starting, .connecting, .verifying, .reasserting, .disconnecting: return "arrow.triangle.2.circlepath.circle.fill"
        case .failed: return "exclamationmark.circle.fill"
        default: return "circle"
        }
    }

    private var statusColor: Color {
        if model.isSyntheticNodeSession && model.nodes.session != nil { return Color("VeluneAccent") }
        switch model.tunnel.phase {
        case .connected: return Color("VeluneAccent")
        case .failed: return .orange
        default: return .secondary
        }
    }

    private var primaryStatusTitle: String {
        if firstRun { return "未添加配置" }
        if model.isSyntheticNodeSession && model.nodes.session != nil { return "模拟会话已就绪" }
        switch model.tunnel.phase {
        case .unconfigured, .disconnected, .unavailable: return "未连接"
        case .preparing: return "正在读取配置"
        case .starting, .connecting:
            #if os(macOS)
            return model.macDriver.tunEnabled ? "正在启动 TUN" : (model.macDriver.systemProxyEnabled ? "正在启用系统代理" : "正在启动代理核心")
            #else
            return "正在连接"
            #endif
        case .verifying: return "正在确认会话"
        case .connected:
            #if os(macOS)
            return model.macDriver.accessStatusSummary
            #else
            return "已连接"
            #endif
        case .reasserting: return "正在恢复连接"
        case .disconnecting: return "正在断开"
        case .failed: return "连接未完成"
        }
    }

    private var statusSubtitle: String? {
        if firstRun { return "添加订阅或本地文件后即可连接。" }
        if let notice = model.pendingBackgroundUpdateNotice { return notice }
        if let progress = model.preparationProgress { return progress.title }
        #if os(macOS)
        if model.tunnel.phase == .connected {
            if model.macDriver.isTunActive, let device = model.macDriver.activeTunDeviceName {
                if let port = model.macDriver.activeMixedPort, port > 0 {
                    return "虚拟网卡 \(device) · 127.0.0.1:\(port)"
                }
                return "虚拟网卡 \(device)"
            }
            if let port = model.macDriver.activeMixedPort, port > 0 {
                return "本机回环 127.0.0.1:\(port)"
            }
        }
        #endif
        if !model.tunnel.canDisconnect, let readiness = model.selectedReadiness {
            switch readiness.state {
            case .ready: return model.selected?.name
            case .readyStale: return model.selected.map { "\($0.name) · 待检查更新" } ?? "本地版本可用，连接后将后台检查更新"
            case .missingAttachment: return "缺少本地附件，请先补齐文件"
            case .missing, .versionMismatch, .corrupted: return "需先完成本地校验与准备"
            }
        }
        return model.selected?.name
    }
}
