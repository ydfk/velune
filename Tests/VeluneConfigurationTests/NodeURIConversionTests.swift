import Foundation
import Testing
@testable import VeluneConfiguration

private let uriTestSource = Data("trojan://synthetic@example.invalid:443#Node".utf8)
private let uriTestYAML = Data("mode: rule\nrules: ['MATCH,DIRECT']\n".utf8)
private func uriSnapshot(_ source: Data = uriTestSource, name: String = "Node") throws -> ConvertedNodeProfile {
    try ConvertedNodeProfile(source: source, yaml: uriTestYAML, nodes: [.init(name: name, type: "trojan")])
}
private func uriReply(source: Data = uriTestSource, nodes: [[String: Any]]? = nil) throws -> Data {
    try JSONSerialization.data(withJSONObject: ["schemaVersion": 1, "conversion": [
        "schemaVersion": 1, "sourceSHA256": ConvertedNodeProfile.digest(source),
        "yaml": String(decoding: uriTestYAML, as: UTF8.self),
        "nodes": nodes ?? [["name": "Node", "type": "trojan", "skipsCertificateVerification": false]]
    ]])
}
struct NodeURIConversionTests {
    @Test func additionalProtocolKindsKeepCertificateFlagsAndNames() throws {
        let types = ["ss", "vless", "trojan", "vmess", "hysteria2", "tuic", "anytls"]
        let nodes = types.map { ["name": "Node " + $0, "type": $0, "skipsCertificateVerification": true] as [String: Any] }
        let result = try ConvertedNodeProfile.decodeReply(uriReply(nodes: nodes), source: uriTestSource)
        #expect(result.nodes.map(\.type) == types)
        #expect(result.nodes.allSatisfy { $0.skipsCertificateVerification })
    }
    @Test func wireSnapshotBindsExactInputAndPreservesYAML() throws {
        let result = try ConvertedNodeProfile.decodeReply(uriReply(), source: uriTestSource)
        #expect(result.yaml == uriTestYAML && result.nodes.count == 1 && result.sourceSHA256.count == 64)
        #expect(!result.nodes[0].skipsCertificateVerification)
        #expect(throws: NodeURIConversionError.self) { try result.validate(source: Data("changed".utf8)) }
        let unsafe = try ConvertedNodeProfile.decodeReply(uriReply(nodes: [
            ["name": "不校验证书", "type": "vless", "skipsCertificateVerification": true]
        ]), source: uriTestSource)
        #expect(unsafe.nodes[0].skipsCertificateVerification)
    }
    @Test func rejectsBadWireIdentityMetadataAndAmbiguousEnvelope() throws {
        for object: [String: Any] in [
            ["schemaVersion": 2], ["schemaVersion": 1],
            ["schemaVersion": 1, "failure": ["line": -1, "code": "invalidURI"]],
            ["schemaVersion": 1, "failure": ["line": 0, "code": "private-token"]],
            ["schemaVersion": 1, "failure": ["line": 0, "code": "invalidURI"], "conversion": [
                "schemaVersion": 1, "sourceSHA256": ConvertedNodeProfile.digest(uriTestSource), "yaml": "mode: rule",
                "nodes": [["name": "Node", "type": "trojan", "skipsCertificateVerification": false]]
            ]]
        ] {
            #expect(throws: NodeURIConversionError(.unavailable)) {
                try ConvertedNodeProfile.decodeReply(JSONSerialization.data(withJSONObject: object), source: uriTestSource)
            }
        }
        #expect(throws: NodeURIConversionError.self) {
            try ConvertedNodeProfile.decodeReply(uriReply(source: Data("different".utf8)), source: uriTestSource)
        }
        for names in [[], ["duplicate", "duplicate"], ["DIRECT"], ["PASS-RULE"], ["Velune"], ["hidden\u{202e}"], [String(repeating: "x", count: 129)]] {
            let nodes = names.map { ["name": $0, "type": "trojan", "skipsCertificateVerification": false] as [String: Any] }
            #expect(throws: NodeURIConversionError.self) { try ConvertedNodeProfile.decodeReply(uriReply(nodes: nodes), source: uriTestSource) }
        }
        #expect(throws: NodeURIConversionError.self) {
            try ConvertedNodeProfile.decodeReply(uriReply(nodes: [["name": "Other", "type": "http", "skipsCertificateVerification": false]]), source: uriTestSource)
        }
        #expect(throws: NodeURIConversionError.self) { try ConvertedNodeProfile.decodeReply(Data("private-token".utf8), source: uriTestSource) }
    }
    @Test func finiteFailureNeverEchoesUnknownContentAndBoundsMemory() throws {
        let data = try JSONSerialization.data(withJSONObject: ["schemaVersion": 1, "failure": ["line": 3, "code": "unsupportedParameters"]])
        #expect(throws: NodeURIConversionError(.unsupportedParameters, line: 3)) {
            try ConvertedNodeProfile.decodeReply(data, source: uriTestSource)
        }
        #expect(NodeURIConversionError(.invalidURI, line: 3).message.contains("第 3 条输入行"))
        #expect(throws: NodeURIConversionError.self) { try uriSnapshot(Data()) }
        #expect(throws: NodeURIConversionError.self) { try uriSnapshot(Data(repeating: 1, count: ConvertedNodeProfile.maximumInputBytes + 1)) }
        #expect(throws: NodeURIConversionError.self) {
            try ConvertedNodeProfile(source: uriTestSource, yaml: Data(repeating: 1, count: ConvertedNodeProfile.maximumResultBytes + 1), nodes: [.init(name: "Node", type: "trojan")])
        }
    }
}

@MainActor private final class HeldNodeURIConverter: NodeURIConverting {
    var hold = false
    var failure: (any Error)?
    var wrongIdentity = false
    private var pending: CheckedContinuation<ConvertedNodeProfile, any Error>?
    private var waiter: CheckedContinuation<Void, Never>?
    func convert(_ source: Data) async throws -> ConvertedNodeProfile {
        if hold { hold = false; return try await withCheckedThrowingContinuation { pending = $0; waiter?.resume(); waiter = nil } }
        if let failure { throw failure }
        return try uriSnapshot(wrongIdentity ? Data("wrong".utf8) : source)
    }
    func wait() async { if pending != nil { return }; await withCheckedContinuation { waiter = $0 } }
    func answer(_ value: ConvertedNodeProfile) { pending?.resume(returning: value); pending = nil }
}
@MainActor struct NodeURIImportControllerTests {
    @Test func editFencesLateReplyAndInvalidatesPriorSnapshot() async throws {
        let converter = HeldNodeURIConverter(), controller = NodeURIImportController(converter: converter)
        controller.input = String(decoding: uriTestSource, as: UTF8.self)
        await controller.convert(); #expect(controller.snapshot != nil)
        converter.hold = true
        let work = Task { await controller.convert() }; await converter.wait()
        controller.input += "#changed"
        converter.answer(try uriSnapshot()); await work.value
        #expect(controller.snapshot == nil && !controller.converting && controller.failure == nil)
    }
    @Test func deactivateClearsPreviewAndKeepsDraftWhileFencingLateReply() async throws {
        let converter = HeldNodeURIConverter(), controller = NodeURIImportController(converter: converter)
        controller.input = String(decoding: uriTestSource, as: UTF8.self)
        await controller.convert(); #expect(controller.snapshot != nil)
        converter.hold = true; let work = Task { await controller.convert() }; await converter.wait()
        controller.deactivate(); converter.answer(try uriSnapshot()); await work.value
        #expect(controller.snapshot == nil && !controller.converting && controller.failure == nil)
        #expect(Data(controller.input.utf8) == uriTestSource)
    }
    @Test func canonicalEquivalentEditStillInvalidatesByteBoundSnapshot() async throws {
        let controller = NodeURIImportController(converter: HeldNodeURIConverter())
        controller.input = "trojan://synthetic@example.invalid:443#\u{e9}"
        await controller.convert(); #expect(controller.snapshot != nil)
        let previous = controller.input
        controller.input = "trojan://synthetic@example.invalid:443#e\u{301}"
        #expect(controller.input == previous)
        #expect(controller.snapshot == nil)
    }
    @Test func closeAndCancelDoNotPublishLatePlaintext() async throws {
        for close in [true, false] {
            let converter = HeldNodeURIConverter(), controller = NodeURIImportController(converter: converter)
            controller.input = String(decoding: uriTestSource, as: UTF8.self)
            converter.hold = true; let work = Task { await controller.convert() }; await converter.wait()
            if close { controller.close() } else { controller.cancel() }
            converter.answer(try uriSnapshot()); await work.value
            #expect(controller.snapshot == nil && !controller.converting)
            #expect(close ? controller.input.isEmpty : !controller.input.isEmpty)
        }
    }
    @Test func newConversionWinsAndProviderFailureCannotLeakOrKeepOldPreview() async throws {
        let converter = HeldNodeURIConverter(), controller = NodeURIImportController(converter: converter)
        controller.input = String(decoding: uriTestSource, as: UTF8.self)
        converter.hold = true; let old = Task { await controller.convert() }; await converter.wait()
        controller.input = "trojan://new@example.invalid:443"
        await controller.convert()
        let digest = controller.snapshot?.sourceSHA256
        converter.answer(try uriSnapshot()); await old.value
        #expect(controller.snapshot?.sourceSHA256 == digest)
        converter.failure = NSError(domain: "private-token", code: 1)
        await controller.convert()
        #expect(controller.snapshot == nil && controller.failure?.contains("private-token") == false)
        converter.failure = nil; converter.wrongIdentity = true
        await controller.convert()
        #expect(controller.snapshot == nil && controller.failure != nil)
    }
    @Test func emptyAndOversizeInputNeverProducesPreview() async {
        let controller = NodeURIImportController(converter: HeldNodeURIConverter())
        await controller.convert(); #expect(controller.snapshot == nil && controller.failure != nil)
        controller.input = String(repeating: "x", count: ConvertedNodeProfile.maximumInputBytes + 1)
        await controller.convert(); #expect(controller.snapshot == nil && controller.failure != nil)
    }
}
