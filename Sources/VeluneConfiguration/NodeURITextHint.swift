import Foundation

// 仅为有界 QR 内容选择草稿入口，不验证凭据，也不打开或转换链接。
public enum NodeURITextHint {
    private static let base64Alphabet = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/=_-")
    public static func recognizes(_ text: String) -> Bool {
        guard !text.isEmpty, text.utf8.count <= SubscriptionAddress.maximumUTF8Bytes else { return false }
        if knownLines(text) { return true }
        let compact = text.filter { !$0.isWhitespace }
        guard compact.unicodeScalars.allSatisfy({
            base64Alphabet.contains($0)
        }) else { return false }
        var standard = compact.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        let remainder = standard.utf8.count % 4
        guard remainder != 1 else { return false }
        if remainder > 0 { standard += String(repeating: "=", count: 4 - remainder) }
        guard let data = Data(base64Encoded: standard), data.count <= SubscriptionAddress.maximumUTF8Bytes,
              let decoded = String(data: data, encoding: .utf8) else { return false }
        return knownLines(decoded)
    }
    private static func knownLines(_ text: String) -> Bool {
        let lines = text.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        guard !lines.isEmpty, lines.count <= ConvertedNodeProfile.maximumCount else { return false }
        return lines.allSatisfy { line in
            guard let boundary = line.range(of: "://") else { return false }
            return ["ss", "vless", "trojan", "vmess", "hysteria2", "hy2", "tuic", "anytls"]
                .contains(String(line[..<boundary.lowerBound]).lowercased())
        }
    }
}
