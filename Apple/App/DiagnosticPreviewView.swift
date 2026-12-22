import SwiftUI
#if os(macOS)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif

struct DiagnosticPreviewView: View {
    let report: DiagnosticReport
    @State private var document = DiagnosticDocument()
    @State private var exporting = false
    @State private var notice: String?
    @State private var copied = false
    var body: some View {
        Form {
            Section {
                Text("只包含状态代码、版本和已加载的事件摘要，不包含配置原文、订阅链接、节点名称、访问地址或账号标识。")
                    .foregroundStyle(.secondary)
                Text("保存后由你决定是否分享；应用不会自动上传。即使有摘要，也不能据此判断真实网络已经可用。")
                    .foregroundStyle(.secondary)
            }
            if report.logAccess == .failed {
                Section("读取未完成") {
                    Text(report.coverage == nil
                        ? "最近一次读取内核摘要失败；文件仅包含状态与版本。返回日志页刷新后可重试。"
                        : "最近一次读取失败；文件保留上次成功读取的摘要，读取时间如下。返回日志页刷新后可重试。")
                        .foregroundStyle(.secondary).accessibilityIdentifier("diagnostic-read-failure")
                }
            }
            Section("范围") {
                LabeledContent("生成时间", value: Date(timeIntervalSince1970: Double(report.generatedAtMilliseconds) / 1000).displayDateTime)
                LabeledContent("已加载摘要", value: report.entries.count.formatted()).accessibilityIdentifier("diagnostic-loaded")
                if let coverage = report.coverage {
                    LabeledContent("来源", value: report.logAccess == .failed ? "上次成功读取的快照" : coverage.currentSource ? "当前读取的记录流" : "上次读取的快照")
                    LabeledContent("读取时间", value: Date(timeIntervalSince1970: Double(coverage.recordedAtMilliseconds) / 1000).displayDateTime)
                    if coverage.moreAvailable { Text("还有更早的摘要未加载，本文件不会包含它们。").foregroundStyle(.secondary) }
                    LabeledContent("内核已覆盖记录", value: coverage.evictedAtLastRead.formatted())
                } else { Text(report.logAccess == .failed ? "未包含内核摘要，仅包含状态与版本。" : "尚未读取到内核摘要，文件只包含以下状态与版本。").foregroundStyle(.secondary) }
            }
            Section("状态与版本") {
                LabeledContent("来源类型", value: modeTitle)
                LabeledContent("应用", value: report.environment.appVersion ?? "未提供")
                LabeledContent("内核", value: report.coreVersion)
                LabeledContent("系统", value: "\(report.environment.osMajor).\(report.environment.osMinor).\(report.environment.osPatch)")
                LabeledContent("连接阶段", value: report.host.phaseTitle)
                LabeledContent("系统状态", value: report.host.systemStatusTitle)
                if let failure = report.host.failure { LabeledContent("错误代码", value: failure).textSelection(.enabled) }
            }
            if let attempt = report.recentAttempt {
                Section("最近一次连接尝试") {
                    LabeledContent("目标", value: attempt.target.title)
                    LabeledContent("缓存命中", value: attempt.cacheHitReason.title)
                    LabeledContent("资源", value: "\(attempt.resourceCount) 项 / \(Int64(attempt.resourceBytes).formatted(.byteCount(style: .file)))")
                    if let stage = attempt.lastConfirmedStage {
                        LabeledContent("最后确认阶段", value: stage.title)
                    }
                    if let failure = attempt.firstFailure {
                        LabeledContent("首个失败", value: failure.stage.title)
                        if let domain = failure.errorDomain, let code = failure.errorCode {
                            LabeledContent("错误代码", value: "\(domain) (\(code))").textSelection(.enabled)
                        }
                    }
                    if !attempt.stages.isEmpty {
                        DisclosureGroup("阶段耗时") {
                            ForEach(Array(attempt.stages.enumerated()), id: \.offset) { _, item in
                                LabeledContent(item.stage.title, value: item.durationMs.map { "\($0) ms" } ?? "—")
                                    .font(.caption.monospacedDigit())
                            }
                        }
                    }
                }
            }
            if let notice { Section { Text(notice).foregroundStyle(.secondary).accessibilityIdentifier("diagnostic-notice") } }
            Section {
                Button(copied ? "已复制脱敏诊断" : "复制脱敏诊断", systemImage: "doc.on.doc", action: copySummary)
                Button("保存诊断文件", systemImage: "square.and.arrow.up", action: save).accessibilityIdentifier("diagnostic-save")
            }
        }.formStyle(.grouped).navigationTitle("诊断摘要预览")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .fileExporter(isPresented: $exporting, document: document, contentTypes: [.json], defaultFilename: filename) { outcome in
            document = DiagnosticDocument()
            switch outcome { case .success: notice = "已保存诊断摘要。"; case .failure: notice = "保存未完成，请重试。" }
        } onCancellation: { document = DiagnosticDocument(); notice = "已取消保存。" }
    }
    private var filename: String {
        #if DEBUG && targetEnvironment(simulator)
        if ProcessInfo.processInfo.environment["VELUNE_UI_TEST_SYSTEM_DIAGNOSTIC"] == "1",
           let id = UUID(uuidString: ProcessInfo.processInfo.environment["VELUNE_UI_TEST_ROOT"] ?? "") { return "Velune Diagnostic Test " + id.uuidString }
        #endif
        return "Velune Diagnostics " + Date().formatted(.iso8601.year().month().day().time(includingFractionalSeconds: false).dateTimeSeparator(.space).timeSeparator(.omitted))
    }
    private func copySummary() {
        let text = report.clipboardSummary()
        #if os(macOS)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        #elseif canImport(UIKit)
        UIPasteboard.general.string = text
        #endif
        copied = true
        notice = "已复制脱敏诊断文本。"
    }
    private func save() {
        do { document = DiagnosticDocument(data: try report.encoded()); exporting = true; notice = nil }
        catch { notice = "未能生成诊断摘要，请返回刷新后重试。" }
    }
    private var modeTitle: String {
        switch report.host.mode { case .system: "系统接口"; case .localCore: "模拟器本地核心测试"; case .synthetic: "合成测试" }
    }
}
