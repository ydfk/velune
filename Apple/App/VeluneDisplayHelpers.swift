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

/// 只读 YAML 查看弹窗：基于原生只读大文本视图渲染（避开 SwiftUI 单一 Text 超出纹理上限导致的空白问题），支持换行切换、一键复制与文本划选，严禁修改。
struct YAMLViewerSheet: View {
    let title: String
    let notice: String?
    let content: String
    var onRevealInFinder: (() async -> Void)? = nil
    @Environment(\.dismiss) private var dismiss
    @State private var copied = false
    @State private var wordWrap = true

    private var statsText: String {
        let byteCount = Int64(content.utf8.count)
        let lines = content.isEmpty ? 0 : content.utf8.reduce(1) { $1 == 0x0A ? $0 + 1 : $0 }
        let formattedSize = ByteCountFormatter.string(fromByteCount: byteCount, countStyle: .file)
        return "\(lines.formatted()) 行 · \(formattedSize)"
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "info.circle")
                        .foregroundStyle(Color("VeluneAccent"))
                        .padding(.top, 1)
                    VStack(alignment: .leading, spacing: 2) {
                        if let notice, !notice.isEmpty {
                            Text(notice)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Text(statsText)
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.tertiary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(Color("VeluneAccent").opacity(0.08))
                Divider()

                if content.isEmpty {
                    ContentUnavailableView("暂无配置内容", systemImage: "doc.text")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ReadOnlyYAMLTextView(content: content, wordWrap: wordWrap)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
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
                ToolbarItemGroup(placement: .primaryAction) {
                    #if os(macOS)
                    if let onRevealInFinder {
                        Button {
                            Task { await onRevealInFinder() }
                        } label: {
                            Label("打开目录", systemImage: "folder")
                        }
                        .help("导出只读锁定副本并在访达中打开所在目录")
                    }
                    #endif
                    Button {
                        wordWrap.toggle()
                    } label: {
                        Label(wordWrap ? "滚屏" : "换行", systemImage: wordWrap ? "arrow.left.and.right.text.vertical" : "text.word.spacing")
                    }
                    .help(wordWrap ? "切换为横向滚动不换行" : "切换为自动换行")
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
        .frame(minWidth: 680, idealWidth: 820, minHeight: 500, idealHeight: 640)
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

#if os(iOS)
private struct ReadOnlyYAMLTextView: UIViewRepresentable {
    let content: String
    let wordWrap: Bool

    final class Coordinator {
        var lastContentHash: Int?
        var lastContentLength: Int?
        var lastWordWrap: Bool?
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> UITextView {
        let textView = UITextView()
        textView.isEditable = false
        textView.isSelectable = true
        textView.isScrollEnabled = true
        textView.alwaysBounceVertical = true
        textView.backgroundColor = .clear
        textView.textColor = .label
        textView.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        textView.autocorrectionType = .no
        textView.autocapitalizationType = .none
        textView.spellCheckingType = .no
        textView.dataDetectorTypes = []
        textView.textContainerInset = UIEdgeInsets(top: 12, left: 12, bottom: 16, right: 12)
        textView.textContainer.lineFragmentPadding = 0
        applyWrapMode(textView, wordWrap: wordWrap)
        textView.text = content
        context.coordinator.lastContentHash = content.hashValue
        context.coordinator.lastContentLength = content.utf8.count
        context.coordinator.lastWordWrap = wordWrap
        return textView
    }

    func updateUIView(_ textView: UITextView, context: Context) {
        let nextHash = content.hashValue
        let nextLength = content.utf8.count
        if context.coordinator.lastWordWrap != wordWrap {
            applyWrapMode(textView, wordWrap: wordWrap)
            context.coordinator.lastWordWrap = wordWrap
        }
        if context.coordinator.lastContentHash != nextHash || context.coordinator.lastContentLength != nextLength {
            textView.text = content
            context.coordinator.lastContentHash = nextHash
            context.coordinator.lastContentLength = nextLength
        }
    }

    private func applyWrapMode(_ textView: UITextView, wordWrap: Bool) {
        textView.alwaysBounceHorizontal = !wordWrap
        if wordWrap {
            textView.textContainer.widthTracksTextView = true
            let width = textView.bounds.width > 0 ? textView.bounds.width - 24 : 0
            textView.textContainer.size = CGSize(width: max(width, 0), height: CGFloat.greatestFiniteMagnitude)
            textView.textContainer.lineBreakMode = .byCharWrapping
        } else {
            textView.textContainer.widthTracksTextView = false
            textView.textContainer.size = CGSize(width: 24_000, height: CGFloat.greatestFiniteMagnitude)
            textView.textContainer.lineBreakMode = .byClipping
        }
        textView.layoutManager.invalidateLayout(forCharacterRange: NSRange(location: 0, length: (textView.text as NSString).length), actualCharacterRange: nil)
    }
}
#elseif os(macOS)
private struct ReadOnlyYAMLTextView: NSViewRepresentable {
    let content: String
    let wordWrap: Bool

    final class Coordinator {
        var lastContentHash: Int?
        var lastContentLength: Int?
        var lastWordWrap: Bool?
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = !wordWrap
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder

        let textView = NSTextView()
        textView.isEditable = false
        textView.isSelectable = true
        textView.isRichText = false
        textView.usesFindBar = true
        textView.isIncrementalSearchingEnabled = true
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.drawsBackground = false
        textView.textColor = .labelColor
        textView.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        textView.textContainerInset = NSSize(width: 12, height: 12)
        textView.textContainer?.lineFragmentPadding = 0
        textView.isVerticallyResizable = true
        textView.autoresizingMask = [.width]
        applyWrapMode(scrollView: scrollView, textView: textView, wordWrap: wordWrap)
        textView.string = content
        scrollView.documentView = textView

        context.coordinator.lastContentHash = content.hashValue
        context.coordinator.lastContentLength = content.utf8.count
        context.coordinator.lastWordWrap = wordWrap
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        guard let textView = scrollView.documentView as? NSTextView else { return }
        let nextHash = content.hashValue
        let nextLength = content.utf8.count
        if context.coordinator.lastWordWrap != wordWrap {
            applyWrapMode(scrollView: scrollView, textView: textView, wordWrap: wordWrap)
            context.coordinator.lastWordWrap = wordWrap
        }
        if context.coordinator.lastContentHash != nextHash || context.coordinator.lastContentLength != nextLength {
            textView.string = content
            context.coordinator.lastContentHash = nextHash
            context.coordinator.lastContentLength = nextLength
        }
    }

    private func applyWrapMode(scrollView: NSScrollView, textView: NSTextView, wordWrap: Bool) {
        scrollView.hasHorizontalScroller = !wordWrap
        if wordWrap {
            textView.isHorizontallyResizable = false
            textView.maxSize = NSSize(width: max(scrollView.contentSize.width, 0), height: .greatestFiniteMagnitude)
            textView.textContainer?.widthTracksTextView = true
            textView.textContainer?.containerSize = NSSize(width: max(scrollView.contentSize.width, 0), height: .greatestFiniteMagnitude)
            textView.frame.size.width = max(scrollView.contentSize.width, 0)
        } else {
            textView.isHorizontallyResizable = true
            textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude)
            textView.textContainer?.widthTracksTextView = false
            textView.textContainer?.containerSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude)
        }
        textView.layoutManager?.ensureLayout(for: textView.textContainer!)
    }
}
#endif
