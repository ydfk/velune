import Foundation

public protocol DeferredResourceFailure: Error {
    var deferredResourceSummary: String { get }
}

public protocol ResourceFetching: Sendable {
    func fetchResource(_ url: URL, headers: [String: [String]], maximumSize: Int) async throws -> Data
    func fetchResource(_ url: URL, headers: [String: [String]], maximumSize: Int, requestTimeout: TimeInterval, resourceTimeout: TimeInterval) async throws -> Data
}

public extension ResourceFetching {
    func fetchResource(_ url: URL, headers: [String: [String]], maximumSize: Int, requestTimeout: TimeInterval, resourceTimeout: TimeInterval) async throws -> Data {
        try await fetchResource(url, headers: headers, maximumSize: maximumSize)
    }
}

enum ResourceRequestHeaders {
    static func acceptsValue(_ value: String, maximumSize: Int) -> Bool {
        value.utf8.count <= maximumSize && value.utf8.allSatisfy { $0 == 9 || ($0 >= 32 && $0 != 127) }
    }

    static func accepts(_ headers: [String: [String]]) -> Bool {
        guard headers.count <= 32 else { return false }
        let forbidden: Set<String> = [
            "host", "cookie", "content-length", "connection", "transfer-encoding", "proxy-authorization",
            "if-none-match", "if-modified-since", "range", "accept-encoding"
        ]
        let punctuation = Set("!#$%&'*+-.^_`|~".utf8)
        for (name, values) in headers {
            guard !name.isEmpty, name.utf8.count <= 128, !forbidden.contains(name.lowercased()),
                  name.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || punctuation.contains($0) }),
                  !values.isEmpty, values.count <= 16, values.reduce(0, { $0 + $1.utf8.count }) <= 8192,
                  values.allSatisfy({ acceptsValue($0, maximumSize: 8192) }) else { return false }
        }
        return true
    }
}
