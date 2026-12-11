import SwiftUI

struct LogView: View {
    let report: ProviderReport?
    let host: DiagnosticHostState
    @State private var controller: LogController
    @State private var automatic = true
    @State private var visible = false
    @State private var clearing = false
    @State private var preview: DiagnosticReport?
    @Environment(\.scenePhase) private var scenePhase
    init(driver: any CoreControlling, report: ProviderReport?, host: DiagnosticHostState, cache: LogHistoryCache) {
        self.report = report; self.host = host; _controller = State(initialValue: LogController(driver: driver, cache: cache))
    }
    private struct ReadKey: Hashable { let session: UUID?; let revision: UUID?; let visible: Bool; let active: Bool }
    var body: some View {
        Form {
            Section {
                Text("仅保留内核最近 256 条事件摘要。原始错误、地址和名称已隐藏；摘要分类不能替代完整原因。")
                    .foregroundStyle(.secondary)
                if host.mode == .localCore { Text("本地核心测试，不访问 iCloud 或建立系统隧道。").foregroundStyle(.secondary) }
                if host.mode == .synthetic { Text("合成日志摘要测试，不访问 iCloud 或建立系统隧道。").foregroundStyle(.secondary) }
                if report?.isReady != true { Text("当前未读取运行中的内核；可查看上次已读取的快照或导出当前状态。").foregroundStyle(.secondary) }
            }
            Section {
                Picker("摘要级别", selection: Binding(get: { controller.minimumLevel }, set: { level in Task { await controller.setLevel(level) } })) {
                    ForEach(CoreLogLevel.allCases, id: \.self) { Text($0.title).tag($0) }
                }.disabled(controller.session == nil || controller.mutating).accessibilityIdentifier("log-level")
                Toggle("自动刷新", isOn: $automatic).accessibilityIdentifier("log-auto")
                if let snapshot = controller.snapshot {
                    LabeledContent("内核记录级别", value: snapshot.page.captureLevel.title)
                    LabeledContent("已加载", value: snapshot.entries.count.formatted()).accessibilityIdentifier("log-loaded")
                    LabeledContent("读取时间", value: snapshot.readAt.formatted(date: .omitted, time: .standard))
                    LabeledContent("内核已覆盖", value: snapshot.page.evicted.formatted())
                    if report != snapshot.source { Text("显示上次读取的快照。").foregroundStyle(.secondary) }
                }
            } footer: { Text("最新记录在前；继续加载时暂停自动刷新。更改级别会影响后续记录与本页筛选；每次连接默认信息级别，调试会产生更多记录。时间为收到事件的时间，不是完整访问历史。") }
            if let failure = controller.failure { Section { Text(failure).foregroundStyle(.secondary).accessibilityIdentifier("log-error") } }
            if controller.loading && controller.snapshot == nil { Section { ProgressView("正在读取摘要…") } }
            if let snapshot = controller.snapshot {
                if snapshot.entries.isEmpty {
                    Section { ContentUnavailableView("还没有此级别的摘要", systemImage: "text.alignleft", description: Text("后续事件会继续记录，也可调整记录级别。")) }
                } else {
                    Section("事件摘要") {
                        ForEach(snapshot.entries) { entry in
                            NavigationLink { LogEntryDetail(entry: entry) } label: {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(entry.kind.title)
                                    Text(entry.level.title + " · " + Date(timeIntervalSince1970: Double(entry.recordedAtMilliseconds) / 1000).formatted(date: .omitted, time: .standard))
                                        .font(.caption).foregroundStyle(.secondary)
                                    if entry.reason != .none { Text(entry.reason.title).font(.caption).foregroundStyle(.secondary) }
                                }.padding(.vertical, 3)
                            }.accessibilityIdentifier("log-entry-" + String(entry.sequence))
                        }
                        if snapshot.page.nextBefore != nil {
                            Button("加载更早摘要") { automatic = false; Task { await controller.older() } }
                                .disabled(controller.loading || controller.mutating).accessibilityIdentifier("log-more")
                        }
                    }
                }
            }
            Section {
                Button("预览诊断摘要", systemImage: "doc.text.magnifyingglass") { makePreview() }.accessibilityIdentifier("diagnostic-preview")
                Button("清除内核摘要", role: .destructive) { clearing = true }
                    .disabled(controller.session == nil || controller.mutating).accessibilityIdentifier("log-clear")
            }
        }.formStyle(.grouped).navigationTitle("日志与诊断")
        .toolbar { Button("刷新", systemImage: "arrow.clockwise") { Task { await controller.reload() } }
            .disabled(controller.session == nil || controller.loading || controller.mutating).accessibilityIdentifier("log-refresh") }
        .onChange(of: report, initial: true) { _, value in controller.bind(value) }
        .onAppear { visible = true }
        .onDisappear { visible = false; controller.suspend() }
        .task(id: ReadKey(session: controller.session?.sessionID, revision: controller.session?.identity?.revisionID, visible: visible, active: scenePhase == .active)) {
            guard visible, scenePhase == .active else { return }
            await controller.reload()
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
                if automatic && !controller.loading && !controller.mutating { await controller.reload() }
            }
        }
        .alert("清除当前内核摘要？", isPresented: $clearing) {
            Button("清除摘要", role: .destructive) { Task { await controller.clear() } }
            Button("取消", role: .cancel) {}
        } message: { Text("只清除当前内核保留的摘要；后续事件会继续记录。已保存的诊断文件不会被删除。") }
        .navigationDestination(isPresented: Binding(get: { preview != nil }, set: { if !$0 { preview = nil } })) {
            if let preview { DiagnosticPreviewView(report: preview) }
        }
    }
    private func makePreview() {
        #if os(macOS)
        let platform = DiagnosticEnvironment.Platform.macOS
        #else
        let platform = DiagnosticEnvironment.Platform.iOS
        #endif
        let environment = DiagnosticEnvironment(platform: platform, os: ProcessInfo.processInfo.operatingSystemVersion,
            appVersion: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
            buildVersion: Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String)
        preview = DiagnosticReport(environment: environment, host: host, snapshot: controller.snapshot, current: report, logReadFailed: controller.lastReadFailed)
    }

}

private struct LogEntryDetail: View {
    let entry: CoreLogEntry
    var body: some View {
        Form {
            Section { LabeledContent("事件", value: entry.kind.title); LabeledContent("级别", value: entry.level.title)
                LabeledContent("记录时间", value: Date(timeIntervalSince1970: Double(entry.recordedAtMilliseconds) / 1000).formatted())
                LabeledContent("分类", value: entry.reason.title)
                LabeledContent("事件代码", value: entry.kind.rawValue + "/" + entry.reason.rawValue).textSelection(.enabled) }
            Section { Text("原始消息未保存在摘要中。这里的分类仅供排查方向参考，不提供目标、节点名称或完整错误。")
                    .foregroundStyle(.secondary) }
        }.formStyle(.grouped).navigationTitle("事件摘要")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
    }
}
