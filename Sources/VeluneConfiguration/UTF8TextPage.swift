import Foundation

public struct UTF8TextPage: Equatable, Sendable {
    public static let maximumPageBytes = 8192
    public let text: String
    public let nextOffset: Int?
    public init(data: Data, offset: Int) throws {
        guard data.count <= ConvertedNodeProfile.maximumResultBytes, offset >= 0, offset <= data.count else {
            throw NodeURIConversionError(.unavailable)
        }
        func byte(_ position: Int) -> UInt8 { data[data.index(data.startIndex, offsetBy: position)] }
        guard offset == data.count || byte(offset) & 0xc0 != 0x80 else { throw NodeURIConversionError(.unavailable) }
        var end = min(data.count, offset + Self.maximumPageBytes)
        // 不拆开 UTF-8 字符，下一段仍从完整字符开始。
        while end > offset && end < data.count && byte(end) & 0xc0 == 0x80 { end -= 1 }
        guard end > offset || offset == data.count else { throw NodeURIConversionError(.unavailable) }
        let range = data.index(data.startIndex, offsetBy: offset)..<data.index(data.startIndex, offsetBy: end)
        guard let decoded = String(data: data[range], encoding: .utf8) else { throw NodeURIConversionError(.unavailable) }
        text = decoded; nextOffset = end < data.count ? end : nil
    }
}
