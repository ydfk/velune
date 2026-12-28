import Foundation
import Testing
@testable import VeluneTunnel

struct CoreControlTests {
    private let group = ProxyGroupSummary(name: "Choice", type: "Selector", selected: "A", selectable: true, memberCount: 2)

    @Test func codecChecksRequestLimitsAndReplyShape() throws {
        #expect(throws: CoreControlFailure.invalidRequest) {
            try CoreControlCodec.encode(CoreControlRequest(.members))
        }
        #expect(throws: CoreControlFailure.invalidRequest) {
            try CoreControlCodec.encode(CoreControlRequest(.groups, limit: 33))
        }
        let request = CoreControlRequest(.groups, limit: 1)
        let page = CoreControlReply(groups: ProxyGroupPage(items: [group], total: 2, nextOffset: 1))
        let restored = try CoreControlCodec.reply(from: JSONEncoder().encode(page), matching: request)
        #expect(restored.groups?.nextOffset == 1)
        let looping = CoreControlReply(groups: ProxyGroupPage(items: [group], total: 2, nextOffset: 0))
        #expect(throws: TunnelMessageError.invalidMessage) { try looping.validate(for: request) }
    }

    @Test func modeAndSelectionRequireMatchingAcknowledgement() {
        let request = CoreControlRequest(.select, group: "Choice", node: "B")
        #expect(throws: TunnelMessageError.invalidMessage) {
            try CoreControlReply(selection: group).validate(for: request)
        }
        #expect(throws: TunnelMessageError.invalidMessage) {
            try CoreControlReply(mode: .direct).validate(for: CoreControlRequest(.setMode, mode: .global))
        }
        #expect(throws: CoreControlFailure.notSelectable) {
            try CoreControlReply(error: .notSelectable).validate(for: request)
        }
        #expect(throws: TunnelMessageError.invalidMessage) {
            try CoreControlReply(error: .busy, mode: .rule).validate(for: request)
        }
    }

    @Test func controlEnvelopesRequireExactSessionAndIdentity() throws {
        let identity = TunnelIdentity(profileID: UUID(), revisionID: UUID()), sessionID = UUID()
        let control = CoreControlRequest(.mode)
        let request = TunnelRequest(command: .control, sessionID: sessionID, identity: identity, control: control)
        #expect(try TunnelMessageCodec.request(from: TunnelMessageCodec.encode(request)) == request)
        let stale = TunnelReply(requestID: request.id,
                                report: ProviderReport(phase: .running, sessionID: UUID(), identity: identity),
                                control: CoreControlReply(mode: .rule))
        #expect(throws: TunnelMessageError.mismatchedSession) {
            try TunnelMessageCodec.reply(from: TunnelMessageCodec.encode(stale), matching: request)
        }
        let unfenced = TunnelRequest(command: .control, control: control)
        #expect(throws: TunnelMessageError.invalidMessage) {
            try TunnelMessageCodec.request(from: TunnelMessageCodec.encode(unfenced))
        }
    }

    @Test func rejectsOversizedControlReplies() {
        #expect(throws: TunnelMessageError.oversizedMessage) {
            try CoreControlCodec.reply(from: Data(repeating: 32, count: CoreControlCodec.maximumBytes + 1),
                                       matching: CoreControlRequest(.mode))
        }
    }
}

@MainActor private final class ControlledCore: CoreControlling {
    var blockedCommand: CoreControlRequest.Command?
    private var blocked: CheckedContinuation<CoreControlReply, any Error>?
    private var entryWaiter: CheckedContinuation<Void, Never>?
    var globalOnNextPage = false
    var selected = "A"
    var mode: ProxyMode = .rule
    var persistence: RoutingPersistence?
    var lastDelayRequest: CoreControlRequest?

    func control(_ request: CoreControlRequest, session: ProviderReport) async throws -> CoreControlReply {
        if request.command == blockedCommand {
            blockedCommand = nil
            return try await withCheckedThrowingContinuation {
                blocked = $0; entryWaiter?.resume(); entryWaiter = nil
            }
        }
        switch request.command {
        case .groups:
            if globalOnNextPage, request.query?.isEmpty != false {
                let first = (request.offset ?? 0) == 0
                let group = ProxyGroupSummary(name: first ? "Choice" : "GLOBAL", type: "Selector",
                                              selected: selected, selectable: true, memberCount: 2)
                return CoreControlReply(groups: ProxyGroupPage(items: [group], total: 2, nextOffset: first ? 1 : nil))
            }
            return CoreControlReply(groups: ProxyGroupPage(items: [
                ProxyGroupSummary(name: request.query ?? "Choice", type: "Selector", selected: selected, selectable: true, memberCount: 2)
            ], total: 1))
        case .mode: return CoreControlReply(mode: mode)
        case .setMode: mode = request.mode!; return CoreControlReply(mode: mode, persistence: persistence)
        case .select: throw CoreControlFailure.notSelectable
        case .delay:
            lastDelayRequest = request
            return CoreControlReply(measurement: ProxyMeasurement(node: request.node ?? "", durationMilliseconds: 42))
        default: throw CoreControlFailure.notFound
        }
    }

    func waitForEntry() async {
        if blocked != nil { return }
        await withCheckedContinuation { entryWaiter = $0 }
    }
    func resolve(_ reply: CoreControlReply) { blocked?.resume(returning: reply); blocked = nil }
}

@Suite(.timeLimit(.minutes(1))) @MainActor
struct NodeControllerTests {
    private func session() -> ProviderReport {
        ProviderReport(phase: .running, sessionID: UUID(), identity: TunnelIdentity(profileID: UUID(), revisionID: UUID()))
    }

    @Test func globalIsAvailableBeforePagingAndNotRepeated() async {
        let driver = ControlledCore()
        driver.mode = .global
        driver.globalOnNextPage = true
        let model = NodeController(driver: driver)
        model.bind(session())
        await model.reload()
        #expect(model.groups.map(\.name) == ["GLOBAL", "Choice"])
        #expect(model.nextGroupsOffset == 1)
        await model.loadMoreGroups()
        #expect(model.groups.map(\.name) == ["GLOBAL", "Choice"])
        #expect(model.nextGroupsOffset == nil)
        #expect(model.failure == nil)
    }

    @Test func ruleModePreservesConfigurationGroupOrder() async {
        let driver = ControlledCore()
        driver.mode = .rule
        driver.globalOnNextPage = true
        let model = NodeController(driver: driver)
        model.bind(session())
        await model.reload()
        #expect(model.groups.map(\.name) == ["Choice"])
        await model.loadMoreGroups()
        #expect(model.groups.map(\.name) == ["Choice", "GLOBAL"])
    }

    @Test func loadingAndAcknowledgedModeComeFromDriver() async {
        let driver = ControlledCore()
        let model = NodeController(driver: driver)
        model.bind(session())
        await model.reload(query: "Choice")
        #expect(model.groups.first?.name == "Choice")
        #expect(model.mode == .rule)
        await model.setMode(.global)
        #expect(model.mode == .global)
        #expect(driver.mode == .global)
    }

    @Test func effectiveChangeWithFailedSaveShowsNoticeAndKeepsActualMode() async {
        let driver = ControlledCore(), model = NodeController(driver: driver)
        model.bind(ProviderReport(phase: .running, sessionID: UUID(),
                                 identity: TunnelIdentity(profileID: UUID(), revisionID: UUID()),
                                 restoration: RoutingRestoration(unavailableChoices: 1)))
        #expect(model.restorationNotice != nil)
        driver.persistence = .unavailable
        await model.setMode(.global)
        #expect(model.mode == .global)
        #expect(model.persistenceNotice != nil)
        driver.persistence = .saved
        await model.setMode(.rule)
        #expect(model.persistenceNotice == nil)
        model.bind(nil)
        #expect(model.restorationNotice == nil)
    }

    @Test func staleGroupPageCannotPopulateNewSession() async {
        let driver = ControlledCore()
        let controller = NodeController(driver: driver)
        controller.bind(session()); driver.blockedCommand = .groups
        let old = Task { await controller.reload(query: "old") }
        await driver.waitForEntry()
        controller.bind(session())
        await controller.reload(query: "new")
        driver.resolve(CoreControlReply(groups: ProxyGroupPage(items: [
            ProxyGroupSummary(name: "old", type: "Selector", selected: "A", selectable: true, memberCount: 2)
        ], total: 1)))
        await old.value
        #expect(controller.groups.first?.name == "new")
    }

    @Test func staleModeResponseCannotChangeNewSessionState() async {
        let driver = ControlledCore()
        let model = NodeController(driver: driver)
        model.bind(session()); await model.reload()
        driver.blockedCommand = .setMode
        let old = Task { await model.setMode(.direct) }
        await driver.waitForEntry()
        model.bind(session())
        driver.resolve(CoreControlReply(mode: .direct))
        await old.value
        #expect(model.mode == nil)
        #expect(!model.mutating)
    }

    @Test func rejectedSelectionNeverChangesDisplayedNode() async {
        let driver = ControlledCore(), controller = NodeController(driver: driver)
        controller.bind(session()); await controller.reload(query: "Choice")
        await #expect(throws: CoreControlFailure.notSelectable) {
            try await controller.select(group: "Choice", node: "B")
        }
        #expect(controller.groups.first?.selected == "A")
        #expect(!controller.mutating)
    }

    @Test func measureForwardsCustomDelayURLAndClampedTimeout() async throws {
        let driver = ControlledCore()
        let controller = NodeController(driver: driver)
        controller.bind(session())
        controller.delayTestURL = "https://cp.cloudflare.com/generate_204"
        controller.delayTestTimeoutMilliseconds = 25000
        #expect(controller.delayTestTimeoutMilliseconds == 10000)

        let measurement = try await controller.measure(group: "Choice", node: "A")
        #expect(measurement.durationMilliseconds == 42)
        #expect(driver.lastDelayRequest?.url == "https://cp.cloudflare.com/generate_204")
        #expect(driver.lastDelayRequest?.timeoutMilliseconds == 10000)
    }
}
