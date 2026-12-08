import Foundation
import Testing
@testable import VeluneTunnel

private final class RoutingCore: RuntimeCoreControlling, @unchecked Sendable {
    private let lock = NSLock()
    private var selected = "A"
    private var mode: ProxyMode = .rule
    private var stopped = false
    var choices: Set<String> = ["A", "B"]

    func control(_ request: CoreControlRequest) throws -> CoreControlReply {
        try lock.withLock {
            guard !stopped else { throw CoreControlFailure.notRunning }
            switch request.command {
            case .select:
                guard request.group == "Choice", let node = request.node, choices.contains(node) else {
                    throw CoreControlFailure.notFound
                }
                selected = node
                return CoreControlReply(selection: ProxyGroupSummary(name: "Choice", type: "Selector",
                                                                     selected: selected, selectable: true, memberCount: choices.count))
            case .setMode: mode = request.mode!; return CoreControlReply(mode: mode)
            case .mode: return CoreControlReply(mode: mode)
            case .members:
                return CoreControlReply(members: ProxyMemberPage(
                    group: ProxyGroupSummary(name: "Choice", type: "Selector", selected: selected, selectable: true, memberCount: choices.count),
                    items: [], total: 0
                ))
            default: throw CoreControlFailure.invalidRequest
            }
        }
    }

    func stop() { lock.withLock { stopped = true } }
}

struct DeviceRoutingTests {
    private func directory() throws -> URL {
        let result = FileManager.default.temporaryDirectory.appendingPathComponent("velune-routing-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: result, withIntermediateDirectories: true)
        return result
    }

    @Test func confirmedChangesSurviveRuntimeRestartAndRemainProfileLocal() throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = DeviceRoutingStore(container: root), id = UUID()
        let first = DeviceRoutingRuntime(core: RoutingCore(), store: store, profileID: id)
        #expect(first.restoration == nil)
        #expect(try first.control(CoreControlRequest(.select, group: "Choice", node: "B")).persistence == .saved)
        #expect(try first.control(CoreControlRequest(.setMode, mode: .global)).persistence == .saved)
        first.stop()
        let core = RoutingCore(), second = DeviceRoutingRuntime(core: core, store: store, profileID: id)
        #expect(second.restoration?.restoredChoices == 1)
        #expect(second.restoration?.notice == nil)
        #expect(try second.control(CoreControlRequest(.mode)).mode == .global)
        #expect(try core.control(CoreControlRequest(.members, group: "Choice")).members?.group.selected == "B")
        #expect(try store.read(profileID: UUID()) == nil)
        #expect(throws: CoreControlFailure.notRunning) { try first.control(CoreControlRequest(.setMode, mode: .direct)) }
        #expect(try store.read(profileID: id)?.mode == .global)
        second.stop()
    }

    @Test func removedNodesAreReportedWithoutDestroyingSavedChoice() throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = DeviceRoutingStore(container: root), id = UUID()
        try store.save(DeviceRoutingPreferences(mode: .direct, choices: ["Choice": "gone", "Removed group": "B"]), profileID: id)
        let core = RoutingCore(), runtime = DeviceRoutingRuntime(core: core, store: store, profileID: id)
        #expect(runtime.restoration?.unavailableChoices == 2)
        #expect(runtime.restoration?.restoredChoices == 0)
        #expect(runtime.restoration?.notice != nil)
        #expect(try core.control(CoreControlRequest(.members, group: "Choice")).members?.group.selected == "A")
        #expect(try runtime.control(CoreControlRequest(.mode)).mode == .direct)
        #expect(try store.read(profileID: id)?.choices["Choice"] == "gone")
        _ = try runtime.control(CoreControlRequest(.select, group: "Choice", node: "B"))
        #expect(try store.read(profileID: id)?.choices["Choice"] == "B")
        runtime.stop()
    }

    @Test func rejectedChoiceNeverReplacesPersistedValue() throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let id = UUID(), store = DeviceRoutingStore(container: root)
        let runtime = DeviceRoutingRuntime(core: RoutingCore(), store: store, profileID: id)
        _ = try runtime.control(CoreControlRequest(.select, group: "Choice", node: "B"))
        #expect(throws: CoreControlFailure.notFound) {
            try runtime.control(CoreControlRequest(.select, group: "Choice", node: "absent"))
        }
        #expect(try store.read(profileID: id)?.choices["Choice"] == "B")
        runtime.stop()
    }

    @Test func writeFailureAcknowledgesEffectiveChangeWithExplicitWarning() throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("blocked directory".utf8).write(to: root.appendingPathComponent("device-routing"))
        let core = RoutingCore()
        let runtime = DeviceRoutingRuntime(core: core, store: DeviceRoutingStore(container: root), profileID: UUID())
        #expect(runtime.restoration?.storageUnavailable == true)
        let reply = try runtime.control(CoreControlRequest(.setMode, mode: .global))
        #expect(reply.mode == .global)
        #expect(reply.persistence == .unavailable)
        #expect(try core.control(CoreControlRequest(.mode)).mode == .global)
        runtime.stop()
    }

    @Test func corruptRecordCannotBeReplacedSilently() throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let id = UUID(), store = DeviceRoutingStore(container: root)
        try store.save(DeviceRoutingPreferences(choices: ["Choice": "B"]), profileID: id)
        let file = root.appendingPathComponent("device-routing").appendingPathComponent(id.uuidString + ".json")
        let corrupt = Data("{invalid".utf8)
        try corrupt.write(to: file)
        let runtime = DeviceRoutingRuntime(core: RoutingCore(), store: store, profileID: id)
        #expect(runtime.restoration?.storageUnavailable == true)
        #expect(try runtime.control(CoreControlRequest(.setMode, mode: .direct)).persistence == .unavailable)
        #expect(try Data(contentsOf: file) == corrupt)
        runtime.stop()
    }

    @Test func concurrentChangesPersistSameFinalChoiceAsCore() async throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let id = UUID(), store = DeviceRoutingStore(container: root), core = RoutingCore()
        let runtime = DeviceRoutingRuntime(core: core, store: store, profileID: id)
        try await withThrowingTaskGroup(of: Void.self) { jobs in
            for index in 0..<30 {
                jobs.addTask {
                    let reply = try runtime.control(CoreControlRequest(.select, group: "Choice", node: index.isMultiple(of: 2) ? "A" : "B"))
                    #expect(reply.persistence == .saved)
                }
            }
            try await jobs.waitForAll()
        }
        let actual = try core.control(CoreControlRequest(.members, group: "Choice")).members?.group.selected
        #expect(try store.read(profileID: id)?.choices["Choice"] == actual)
        runtime.stop()
    }

    @Test func boundedStoreRejectsWrongIdentitySymlinksAndOversizedContent() throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let id = UUID(), store = DeviceRoutingStore(container: root)
        #expect(throws: DeviceRoutingStoreError.self) {
            try store.save(DeviceRoutingPreferences(choices: ["Choice": String(repeating: "a", count: 513)]), profileID: id)
        }
        try store.save(DeviceRoutingPreferences(mode: .rule), profileID: id)
        let file = root.appendingPathComponent("device-routing").appendingPathComponent(id.uuidString + ".json")
        let another = root.appendingPathComponent("device-routing").appendingPathComponent(UUID().uuidString + ".json")
        try FileManager.default.copyItem(at: file, to: another)
        #expect(throws: DeviceRoutingStoreError.self) {
            try store.read(profileID: UUID(uuidString: another.deletingPathExtension().lastPathComponent)!)
        }
        try Data(repeating: 32, count: DeviceRoutingStore.maximumBytes + 1).write(to: file)
        #expect(throws: DeviceRoutingStoreError.self) { try store.read(profileID: id) }
        try FileManager.default.removeItem(at: file)
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: another)
        #expect(throws: DeviceRoutingStoreError.self) { try store.read(profileID: id) }
    }

    @Test func persistenceAnnotationIsValidOnlyForSuccessfulMutations() throws {
        try CoreControlReply(mode: .global, persistence: .saved).validate(for: CoreControlRequest(.setMode, mode: .global))
        #expect(throws: TunnelMessageError.invalidMessage) {
            try CoreControlReply(mode: .global, persistence: .saved).validate(for: CoreControlRequest(.mode))
        }
        #expect(throws: TunnelMessageError.invalidMessage) {
            try CoreControlReply(error: .notFound, persistence: .saved).validate(for: CoreControlRequest(.select, group: "x", node: "y"))
        }
    }
}
