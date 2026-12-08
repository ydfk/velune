import Foundation
import Testing
@testable import VeluneTunnel

struct TunnelMessageTests {
    @Test func validRequestAndReportRoundTrip() throws {
        let request = TunnelRequest()
        #expect(try TunnelMessageCodec.request(from: TunnelMessageCodec.encode(request)) == request)
        let report = ProviderReport(phase: .running, sessionID: UUID(), identity: TunnelIdentity(profileID: UUID(), revisionID: UUID()))
        let reply = TunnelReply(requestID: request.id, report: report)
        #expect(try TunnelMessageCodec.reply(from: TunnelMessageCodec.encode(reply), matching: request) == reply)
    }

    @Test func rejectsUnknownVersionRequestMismatchAndInvalidReadiness() throws {
        let request = TunnelRequest()
        let unknown = Data("{\"version\":2,\"id\":\"\(request.id)\",\"command\":\"status\"}".utf8)
        #expect(throws: TunnelMessageError.unsupportedVersion) { try TunnelMessageCodec.request(from: unknown) }
        let mismatch = TunnelReply(requestID: UUID(), report: ProviderReport(phase: .stopped))
        #expect(throws: TunnelMessageError.mismatchedRequest) {
            try TunnelMessageCodec.reply(from: TunnelMessageCodec.encode(mismatch), matching: request)
        }
        let invalid = TunnelReply(requestID: request.id, report: ProviderReport(phase: .running))
        #expect(throws: TunnelMessageError.invalidMessage) {
            try TunnelMessageCodec.reply(from: TunnelMessageCodec.encode(invalid), matching: request)
        }
    }

    @Test func rejectsMalformedUnknownCommandAndOversizedPayloads() {
        for content in [Data(), Data("not-json".utf8), Data("{\"version\":1,\"id\":\"\(UUID())\",\"command\":\"execute\"}".utf8)] {
            #expect(throws: TunnelMessageError.invalidMessage) { try TunnelMessageCodec.request(from: content) }
        }
        #expect(throws: TunnelMessageError.oversizedMessage) {
            try TunnelMessageCodec.request(from: Data(repeating: 0, count: TunnelMessageCodec.maximumBytes + 1))
        }
    }
}
