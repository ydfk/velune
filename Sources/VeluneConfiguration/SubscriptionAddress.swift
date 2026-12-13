import Foundation

public enum SubscriptionAddress {
    public static let maximumUTF8Bytes = 16384
    public static func parse(_ text: String) throws -> URL {
        guard !text.isEmpty, text.utf8.count <= maximumUTF8Bytes,
              !text.unicodeScalars.contains(where: { CharacterSet.whitespacesAndNewlines.contains($0) || CharacterSet.controlCharacters.contains($0) }),
              let url = URL(string: text) else { throw ProfileLibraryError.invalidSource }
        try validate(url); return url
    }
    static func validate(_ url: URL) throws {
        guard ["http", "https"].contains(url.scheme?.lowercased() ?? ""), url.host != nil,
              url.user == nil, url.password == nil, url.absoluteString.utf8.count <= maximumUTF8Bytes else {
            throw ProfileLibraryError.invalidSource
        }
    }
}
