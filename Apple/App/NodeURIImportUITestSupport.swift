#if DEBUG && targetEnvironment(simulator)
import SwiftUI

enum NodeURIImportUITestSupport {
    static var enabled: Bool {
        QRCodeImportUITestSupport.enabled && ProcessInfo.processInfo.environment["VELUNE_UI_TEST_NODE_URI"] == "1"
    }
    static let qrAddress = "trojan://synthetic%2Bnode@example.invalid:443?allowInsecure=1#QR%20Node"
    static var largeInput: String {
        (1...32).map {
            "trojan://" + String(repeating: "x", count: 600) + "@example.invalid:443?allowInsecure=1#Node%20" + String($0)
        }.joined(separator: "\n")
    }
}
struct NodeURIImportUITestFixtureView: View {
    let onFill: () -> Void
    var body: some View {
        Section("合成节点测试输入") {
            Button("测试：填入分页节点", action: onFill).accessibilityIdentifier("node-uri-test-fill-large")
        }
    }
}
#endif
