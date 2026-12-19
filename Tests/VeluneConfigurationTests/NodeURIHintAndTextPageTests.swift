import Foundation
import Testing
@testable import VeluneConfiguration

struct NodeURIHintAndTextPageTests {
    @Test func qrHintRecognizesDraftCandidatesWithoutValidatingOrExecuting() throws {
        for text in ["ss://not-validated", "VLESS://not-validated", "trojan://not-validated", "vmess://not-validated",
                     "hysteria2://not-validated", "hy2://not-validated", "tuic://not-validated", "anytls://not-validated",
                     " ss://not-validated\n\ntrojan://not-validated "] {
            #expect(NodeURITextHint.recognizes(text))
            #expect(try QRCodePayload(text: text).containsNodeLinks)
            let base64 = Data(text.utf8).base64EncodedString()
            #expect(NodeURITextHint.recognizes(base64))
            #expect(NodeURITextHint.recognizes(base64.replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")))
        }
    }
    @Test func qrHintRejectsOtherActionsOversizeAndMixedUnknownSchemes() {
        for text in ["", "https://example.invalid/sub", "javascript:alert(1)", "file:///private/file",
                     "unknown://anything", "ss://candidate\nunknown://other", String(repeating: "x", count: 16385),
                     String(repeating: "ss://candidate\n", count: 257), Data("javascript:alert(1)".utf8).base64EncodedString()] {
            #expect(!NodeURITextHint.recognizes(text))
        }
    }
    @Test func boundedPagesPreserveEveryUTF8ByteAndNeverSplitCharacters() throws {
        let source = Data((String(repeating: "a", count: 8191) + String(repeating: "界e\u{301}🌊\n", count: 3000)).utf8)
        var offset = 0, recovered = Data(), count = 0
        while true {
            let page = try UTF8TextPage(data: source, offset: offset); count += 1
            #expect(page.text.utf8.count <= UTF8TextPage.maximumPageBytes)
            recovered.append(Data(page.text.utf8))
            guard let next = page.nextOffset else { break }
            #expect(next > offset); offset = next
        }
        #expect(recovered == source && count > 1)
    }
    @Test func boundedPagesRejectInvalidOffsetsEncodingAndTotalLimit() throws {
        #expect(try UTF8TextPage(data: Data(), offset: 0).text.isEmpty)
        #expect(throws: NodeURIConversionError.self) { try UTF8TextPage(data: Data("界".utf8), offset: 1) }
        #expect(throws: NodeURIConversionError.self) { try UTF8TextPage(data: Data([255]), offset: 0) }
        #expect(throws: NodeURIConversionError.self) { try UTF8TextPage(data: Data([0xe0] + Array(repeating: UInt8(0x80), count: 9000)), offset: 0) }
        #expect(throws: NodeURIConversionError.self) { try UTF8TextPage(data: Data([1]), offset: -1) }
        #expect(throws: NodeURIConversionError.self) { try UTF8TextPage(data: Data([1]), offset: 2) }
        #expect(throws: NodeURIConversionError.self) {
            try UTF8TextPage(data: Data(repeating: 1, count: ConvertedNodeProfile.maximumResultBytes + 1), offset: 0)
        }
    }
}
