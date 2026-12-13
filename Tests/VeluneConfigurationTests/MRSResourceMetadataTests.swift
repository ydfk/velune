import Foundation
import Testing
@testable import VeluneConfiguration

struct MRSResourceMetadataTests {
    @Test func onlyExternalDomainAndIPCIDRRuleSetsAcceptMRS() throws {
        let identifier = String(repeating: "b", count: 64) + ".dat"
        for source in [ResourceDescriptor.Source.file, .http] {
            for behavior in ["domain", "ipcidr"] {
                let descriptor = ResourceDescriptor(id: identifier, kind: .rule, name: "二进制规则",
                    sourceType: source, format: "mrs", behavior: behavior,
                    declaredInlineCount: nil, preparedPayloadCount: 2)
                try ResourceMetadataCatalog(schemaVersion: 1, providers: [descriptor]).validate(prepared: true)
            }
        }
        for (kind, source, behavior) in [
            (ResourceDescriptor.Kind.rule, ResourceDescriptor.Source.file, "classical"),
            (.rule, .inline, "domain"), (.proxy, .file, "")
        ] {
            let descriptor = ResourceDescriptor(id: identifier, kind: kind, name: "不支持的组合",
                sourceType: source, format: "mrs", behavior: behavior,
                declaredInlineCount: source == .inline ? 1 : nil, preparedPayloadCount: nil)
            #expect(throws: PreparationCacheError.invalidEntry) {
                try ResourceMetadataCatalog(schemaVersion: 1, providers: [descriptor]).validate(prepared: false)
            }
        }
    }
}
