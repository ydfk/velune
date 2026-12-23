import Foundation
import Observation
import SwiftUI
#if os(macOS)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif

/// 运行配置只读查看结果，清晰区分运行中快照、已准备快照与未生成状态。
enum RuntimeYAMLResult: Sendable {
    case loaded(text: String, title: String, notice: String)
    case unavailable(String)
}

#if os(macOS)
/// 实时流量趋势样本（仅保留脱敏数值，不记录域名或地址）。
struct TrafficPoint: Identifiable, Sendable {
    let id: Int
    let timestamp: Date
    let downRate: Int64
    let upRate: Int64
}

/// macOS 全局轻量流量采样器：仅在已连接期间每秒轮询一次，断开时立即清空停止。
@MainActor @Observable final class TrafficMonitor {
    private(set) var points: [TrafficPoint] = []
    private(set) var currentDownRate: Int64 = 0
    private(set) var currentUpRate: Int64 = 0
    private(set) var peakDownRate: Int64 = 0
    private(set) var peakUpRate: Int64 = 0
    private(set) var totalDownload: Int64 = 0
    private(set) var totalUpload: Int64 = 0
    private(set) var activeConnections: Int = 0
    private(set) var memoryBytes: UInt64?
    private(set) var readFailed = false

    @ObservationIgnored private var pollTask: Task<Void, Never>?
    @ObservationIgnored private var activeSessionID: UUID?
    @ObservationIgnored private var previousSample: ActivitySample?
    @ObservationIgnored private var nextPointID = 0

    func bind(session: ProviderReport?, driver: any CoreControlling) {
        let nextID = session?.isReady == true ? session?.sessionID : nil
        guard nextID != activeSessionID else { return }
        stop()
        guard let session, let sessionID = nextID else { return }
        activeSessionID = sessionID
        pollTask = Task { [weak self] in
            let request = CoreControlRequest(.connections, query: "", limit: 1)
            while !Task.isCancelled {
                guard let self, self.activeSessionID == sessionID else { return }
                do {
                    let reply = try await driver.control(request, session: session)
                    try reply.validate(for: request)
                    guard let page = reply.connections else { throw TunnelMessageError.invalidMessage }
                    guard !Task.isCancelled, self.activeSessionID == sessionID else { return }
                    let now = Date()
                    let sample = ActivitySample(page: page, uptime: ProcessInfo.processInfo.systemUptime, previous: self.previousSample)
                    self.previousSample = sample
                    let down = sample.downRate ?? 0
                    let up = sample.upRate ?? 0
                    self.currentDownRate = down
                    self.currentUpRate = up
                    if down > self.peakDownRate { self.peakDownRate = down }
                    if up > self.peakUpRate { self.peakUpRate = up }
                    self.totalDownload = page.download
                    self.totalUpload = page.upload
                    self.activeConnections = page.activeTotal
                    self.memoryBytes = page.memoryBytes
                    self.readFailed = false
                    self.nextPointID += 1
                    self.points.append(TrafficPoint(id: self.nextPointID, timestamp: now, downRate: down, upRate: up))
                    if self.points.count > 60 {
                        self.points.removeFirst(self.points.count - 60)
                    }
                } catch is CancellationError {
                    return
                } catch {
                    guard !Task.isCancelled, self.activeSessionID == sessionID else { return }
                    self.readFailed = true
                }
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
            }
        }
    }

    func stop() {
        pollTask?.cancel()
        pollTask = nil
        activeSessionID = nil
        previousSample = nil
        points = []
        currentDownRate = 0
        currentUpRate = 0
        peakDownRate = 0
        peakUpRate = 0
        totalDownload = 0
        totalUpload = 0
        activeConnections = 0
        memoryBytes = nil
        readFailed = false
    }
}
#endif

/// 解析名称开头的 Emoji 图形簇，使代理组与节点名称中的 Emoji 作为独立图标清晰呈现。
struct EmojiNameParts: Sendable, Equatable {
    let emoji: String?
    let title: String

    static func split(_ raw: String) -> EmojiNameParts {
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        guard let first = trimmed.first, first.isVeluneDisplayEmoji else {
            return EmojiNameParts(emoji: nil, title: raw)
        }
        let remainder = trimmed.dropFirst().drop(while: { $0.isWhitespace })
        let title = remainder.isEmpty ? raw : String(remainder)
        return EmojiNameParts(emoji: String(first), title: title)
    }
}

private extension Character {
    var isVeluneDisplayEmoji: Bool {
        let scalars = Array(unicodeScalars)
        guard let first = scalars.first else { return false }
        // 避免将普通 ASCII 数字/星号误判为 Emoji（仅当含 VS16/Keycap 时视为 Emoji）。
        if first.isASCII {
            return scalars.contains { $0.value == 0xFE0F || $0.value == 0x20E3 }
        }
        // 国旗区域指示符号。
        if (0x1F1E6...0x1F1FF).contains(first.value) {
            return true
        }
        if first.properties.isEmojiPresentation {
            return true
        }
        if first.properties.isEmoji && scalars.contains(where: { $0.value == 0xFE0F || $0.value == 0x200D }) {
            return true
        }
        return false
    }
}

/// 统一的策略组/节点图标：优先渲染名称中的前导 Emoji，其次可选远端 icon URL，最后回退简洁 SF Symbol。
struct ProxyBadgeIcon: View {
    let emoji: String?
    let iconURL: String?
    let fallbackSymbol: String
    var size: CGFloat = 18

    var body: some View {
        if let emoji {
            Text(emoji)
                .font(.system(size: size))
                .frame(width: size + 4, height: size + 4, alignment: .center)
                .accessibilityHidden(true)
        } else if let iconURL, let url = URL(string: iconURL), url.scheme == "https" || url.scheme == "http" {
            AsyncImage(url: url) { phase in
                switch phase {
                case .success(let image):
                    image.resizable().scaledToFit()
                default:
                    Image(systemName: fallbackSymbol)
                        .font(.system(size: size * 0.78))
                        .foregroundStyle(Color("VeluneAccent"))
                }
            }
            .frame(width: size + 2, height: size + 2)
            .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
            .accessibilityHidden(true)
        } else {
            Image(systemName: fallbackSymbol)
                .font(.system(size: size * 0.78))
                .foregroundStyle(Color("VeluneAccent"))
                .frame(width: size + 4, height: size + 4, alignment: .center)
                .accessibilityHidden(true)
        }
    }
}

/// 支持普通不区分大小写与正则表达式的高亮文本视图。
struct HighlightedText: View {
    let text: String
    let query: String
    var isRegex = false
    var highlightColor: Color = .accentColor

    var body: some View {
        Text(attributed)
    }

    private var attributed: AttributedString {
        var result = AttributedString(text)
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !text.isEmpty else { return result }
        let nsText = text as NSString
        let fullRange = NSRange(location: 0, length: nsText.length)
        var ranges: [Range<String.Index>] = []
        if isRegex {
            if let regex = try? NSRegularExpression(pattern: trimmed, options: [.caseInsensitive]) {
                for match in regex.matches(in: text, range: fullRange).prefix(20) {
                    if let range = Range(match.range, in: text), !range.isEmpty {
                        ranges.append(range)
                    }
                }
            }
        } else {
            var searchStart = text.startIndex
            var count = 0
            while searchStart < text.endIndex, count < 20,
                  let range = text.range(of: trimmed, options: [.caseInsensitive], range: searchStart..<text.endIndex) {
                ranges.append(range)
                searchStart = range.upperBound
                count += 1
            }
        }
        for range in ranges {
            if let lower = AttributedString.Index(range.lowerBound, within: result),
               let upper = AttributedString.Index(range.upperBound, within: result) {
                result[lower..<upper].backgroundColor = highlightColor.opacity(0.24)
                result[lower..<upper].foregroundColor = .primary
            }
        }
        return result
    }
}

/// 只读 YAML 查看弹窗：支持一键复制与文本划选，严禁修改。
struct YAMLViewerSheet: View {
    let title: String
    let notice: String?
    let content: String
    @Environment(\.dismiss) private var dismiss
    @State private var copied = false

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if let notice, !notice.isEmpty {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "info.circle")
                            .foregroundStyle(Color("VeluneAccent"))
                            .padding(.top, 1)
                        Text(notice)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .background(Color("VeluneAccent").opacity(0.08))
                    Divider()
                }
                ScrollView([.vertical, .horizontal]) {
                    Text(content)
                        .font(.system(.footnote, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(14)
                }
            }
            .navigationTitle(title)
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        copyText(content)
                        copied = true
                        Task {
                            try? await Task.sleep(for: .seconds(1.5))
                            copied = false
                        }
                    } label: {
                        Label(copied ? "已复制" : "复制", systemImage: copied ? "checkmark" : "doc.on.doc")
                    }
                    .disabled(content.isEmpty)
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 680, idealWidth: 780, minHeight: 500, idealHeight: 620)
        #endif
    }

    private func copyText(_ text: String) {
        #if os(macOS)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        #elseif canImport(UIKit)
        UIPasteboard.general.string = text
        #endif
    }
}
