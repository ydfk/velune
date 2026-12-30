import SwiftUI

/// 双端站点访问测试页面：分别测速国内常用与国外常用站点，展示可达状态、总延迟、DNS 耗时与 HTTP 状态。
struct SiteConnectivityView: View {
    @Bindable var model: VeluneAppModel

    private var controller: SiteConnectivityController { model.siteConnectivity }

    var body: some View {
        #if os(macOS)
        macOSBody
        #else
        iOSBody
        #endif
    }

    // MARK: - macOS 桌面布局

    #if os(macOS)
    private var macOSBody: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                macSummaryCard

                HStack(alignment: .top, spacing: 16) {
                    macCategoryCard(.domestic)
                    macCategoryCard(.international)
                }
                .fixedSize(horizontal: false, vertical: true)
            }
            .padding(20)
            .frame(maxWidth: 1280, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .top)
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .navigationTitle("访问测试")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                if controller.isTesting {
                    Button("停止", systemImage: "stop.fill") { controller.cancel() }
                } else {
                    Button("全部测试", systemImage: "play.fill") { startAll() }
                }
            }
        }
    }

    private var macSummaryCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .center, spacing: 14) {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 8) {
                        Label("访问测试", systemImage: "speedometer")
                            .font(.title3.weight(.semibold))
                        Text(controller.lastPathLabel ?? model.connectivityPathLabel)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(Color("VeluneAccent"))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(Color("VeluneAccent").opacity(0.12), in: Capsule())
                    }
                    Text(statusSubtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 12)

                HStack(spacing: 8) {
                    Button("仅测国内") { startCategory(.domestic) }
                        .buttonStyle(.bordered)
                        .disabled(controller.isTesting)
                    Button("仅测国外") { startCategory(.international) }
                        .buttonStyle(.bordered)
                        .disabled(controller.isTesting)
                    if controller.isTesting {
                        Button("停止", systemImage: "stop.fill") { controller.cancel() }
                            .buttonStyle(.borderedProminent)
                            .tint(.secondary)
                    } else {
                        Button("全部测试", systemImage: "play.fill") { startAll() }
                            .buttonStyle(.borderedProminent)
                            .tint(Color("VeluneAccent"))
                    }
                }
            }

            Divider()

            HStack(spacing: 24) {
                summaryMetric(for: .domestic)
                Divider().frame(height: 30)
                summaryMetric(for: .international)
                Spacer()
                Text("主数值为 HTTP 响应延迟（不含冷建连 TLS 握手），副标题同时展示首连耗时与 DNS 耗时。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(16)
        .background(.background, in: .rect(cornerRadius: 12, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(.primary.opacity(0.08))
                .allowsHitTesting(false)
        }
    }

    private func summaryMetric(for category: SiteProbeCategory) -> some View {
        let counts = controller.reachableCount(for: category)
        let avg = controller.averageLatencyMs(for: category)
        return HStack(spacing: 10) {
            Image(systemName: category.symbol)
                .font(.title3)
                .foregroundStyle(Color("VeluneAccent"))
            VStack(alignment: .leading, spacing: 2) {
                Text(category.title)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                HStack(spacing: 8) {
                    Text("\(counts.ok)/\(counts.total)")
                        .font(.headline.monospacedDigit())
                    Text(avg.map { "\($0) ms" } ?? "—")
                        .font(.subheadline.monospacedDigit())
                        .foregroundStyle(avg.map(latencyColor) ?? .secondary)
                }
            }
        }
    }

    private func macCategoryCard(_ category: SiteProbeCategory) -> some View {
        let items = controller.targets(in: category)
        let counts = controller.reachableCount(for: category)
        let avg = controller.averageLatencyMs(for: category)
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Label(category.title, systemImage: category.symbol)
                    .font(.subheadline.weight(.semibold))
                Spacer()
                Text("\(counts.ok)/\(counts.total)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                if let avg {
                    Text("平均 \(avg) ms")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(latencyColor(avg))
                }
                Button {
                    startCategory(category)
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.borderless)
                .disabled(controller.isTesting)
                .help("重新测试\(category.title)")
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)

            Divider()

            ForEach(Array(items.enumerated()), id: \.element.id) { index, target in
                if index > 0 { Divider().padding(.leading, 40) }
                siteRow(target, compact: false)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(.background, in: .rect(cornerRadius: 12, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(.primary.opacity(0.08))
                .allowsHitTesting(false)
        }
    }
    #endif

    // MARK: - iOS 移动端布局

    #if !os(macOS)
    private var iOSBody: some View {
        List {
            Section {
                HStack(spacing: 12) {
                    Image(systemName: "speedometer")
                        .font(.title3)
                        .foregroundStyle(Color("VeluneAccent"))
                    VStack(alignment: .leading, spacing: 2) {
                        Text(controller.lastPathLabel ?? model.connectivityPathLabel)
                            .font(.subheadline.weight(.semibold))
                        Text(statusSubtitle)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                }
                .padding(.vertical, 2)

                HStack(spacing: 12) {
                    iosMetricBox(for: .domestic)
                    Divider()
                    iosMetricBox(for: .international)
                }
                .padding(.vertical, 4)

                HStack(spacing: 10) {
                    Button("仅测国内") { startCategory(.domestic) }
                        .buttonStyle(.bordered)
                        .frame(maxWidth: .infinity)
                        .disabled(controller.isTesting)
                    Button("仅测国外") { startCategory(.international) }
                        .buttonStyle(.bordered)
                        .frame(maxWidth: .infinity)
                        .disabled(controller.isTesting)
                }
                .padding(.vertical, 2)
            } footer: {
                Text("通过轻量首跳请求测试当前网络环境，禁用缓存与 Cookie；主数值为 HTTP 响应延迟（不含冷建连 TLS 握手），副标题同时展示首连耗时与 DNS 耗时。点击任意站点可单独重测。")
            }

            ForEach(SiteProbeCategory.allCases) { category in
                Section {
                    ForEach(controller.targets(in: category)) { target in
                        Button {
                            startSingle(target)
                        } label: {
                            siteRow(target, compact: true)
                        }
                        .buttonStyle(.plain)
                        .disabled(controller.isTesting)
                    }
                } header: {
                    HStack {
                        Text(category.title)
                        Spacer()
                        if let avg = controller.averageLatencyMs(for: category) {
                            Text("平均 \(avg) ms")
                                .monospacedDigit()
                        }
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("访问测试")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                if controller.isTesting {
                    Button("停止") { controller.cancel() }
                } else {
                    Button("全部测试") { startAll() }
                        .fontWeight(.semibold)
                }
            }
        }
    }

    private func iosMetricBox(for category: SiteProbeCategory) -> some View {
        let counts = controller.reachableCount(for: category)
        let avg = controller.averageLatencyMs(for: category)
        return VStack(spacing: 3) {
            Text(category.title)
                .font(.caption)
                .foregroundStyle(.secondary)
            Text("\(counts.ok)/\(counts.total)")
                .font(.headline.monospacedDigit())
            Text(avg.map { "\($0) ms" } ?? "—")
                .font(.caption.monospacedDigit())
                .foregroundStyle(avg.map(latencyColor) ?? .secondary)
        }
        .frame(maxWidth: .infinity)
    }
    #endif

    // MARK: - 共享站点行与状态展示

    private func siteRow(_ target: SiteProbeTarget, compact: Bool) -> some View {
        let current = controller.state(for: target)
        return HStack(spacing: 10) {
            stateIndicator(current)
                .frame(width: 18, height: 18)

            VStack(alignment: .leading, spacing: 2) {
                Text(target.name)
                    .font(.body.weight(.medium))
                    .foregroundStyle(.primary)
                Text(compact ? target.host : "\(target.host) · \(target.note)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            VStack(alignment: .trailing, spacing: 2) {
                Text(primaryMetricText(current))
                    .font(.callout.weight(.semibold).monospacedDigit())
                    .foregroundStyle(primaryMetricColor(current))
                if let detail = secondaryDetailText(current) {
                    Text(detail)
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }

            #if os(macOS)
            Button {
                startSingle(target)
            } label: {
                Image(systemName: "arrow.clockwise")
                    .font(.caption)
            }
            .buttonStyle(.borderless)
            .disabled(controller.isTesting)
            .help("单独重测 \(target.name)")
            #endif
        }
        .contentShape(Rectangle())
    }

    @ViewBuilder
    private func stateIndicator(_ state: SiteProbeState) -> some View {
        switch state {
        case .idle:
            Circle().fill(Color.secondary.opacity(0.35)).frame(width: 9, height: 9)
        case .testing:
            ProgressView().controlSize(.small)
        case .reachable:
            Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
        case .restricted:
            Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.orange)
        case .failed:
            Image(systemName: "xmark.circle.fill").foregroundStyle(.red)
        }
    }

    private func primaryMetricText(_ state: SiteProbeState) -> String {
        switch state {
        case .idle: return "未测"
        case .testing: return "测试中…"
        case .reachable(_, let latencyMs, _, _), .restricted(_, let latencyMs, _, _):
            return "\(latencyMs) ms"
        case .failed(let reason, _):
            return reason
        }
    }

    private func primaryMetricColor(_ state: SiteProbeState) -> Color {
        switch state {
        case .reachable(_, let latencyMs, _, _):
            return latencyColor(latencyMs)
        case .restricted:
            return .orange
        case .failed:
            return .red
        default:
            return .secondary
        }
    }

    private func secondaryDetailText(_ state: SiteProbeState) -> String? {
        switch state {
        case .reachable(let code, let latencyMs, let dnsMs, let totalMs):
            return formatDetailParts(status: "HTTP \(code)", latencyMs: latencyMs, dnsMs: dnsMs, totalMs: totalMs)
        case .restricted(let code, let latencyMs, let dnsMs, let totalMs):
            return formatDetailParts(status: "可达(受限 \(code))", latencyMs: latencyMs, dnsMs: dnsMs, totalMs: totalMs)
        case .failed(_, let latencyMs):
            return latencyMs.map { "耗时 \($0) ms" }
        default:
            return nil
        }
    }

    private func formatDetailParts(status: String, latencyMs: Int, dnsMs: Int?, totalMs: Int?) -> String {
        var parts = [status]
        if let totalMs, totalMs > latencyMs + 20 {
            parts.append("首连 \(totalMs) ms")
        }
        if let dnsMs {
            parts.append("DNS \(dnsMs) ms")
        }
        return parts.joined(separator: " · ")
    }

    private func latencyColor(_ ms: Int) -> Color {
        if ms < 200 { return .green }
        if ms <= 600 { return .orange }
        return .red
    }

    private var statusSubtitle: String {
        if controller.isTesting {
            return "正在并发探测站点连通性与延迟…"
        }
        if let testedAt = controller.lastTestedAt {
            return "上次测试于 \(testedAt.displayClock)"
        }
        return "点击「全部测试」检验国内外常用站点连通性与延迟。"
    }

    private func startAll() {
        controller.testAll(
            pathLabel: model.connectivityPathLabel,
            proxyOverride: model.connectivityProxyOverride
        )
    }

    private func startCategory(_ category: SiteProbeCategory) {
        controller.testCategory(
            category,
            pathLabel: model.connectivityPathLabel,
            proxyOverride: model.connectivityProxyOverride
        )
    }

    private func startSingle(_ target: SiteProbeTarget) {
        controller.testSingle(
            target,
            pathLabel: model.connectivityPathLabel,
            proxyOverride: model.connectivityProxyOverride
        )
    }
}
