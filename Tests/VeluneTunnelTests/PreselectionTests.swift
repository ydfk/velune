import Foundation
import Testing
@testable import VeluneTunnel

private final class PreselectionCore: RuntimeCoreControlling, @unchecked Sendable {
    private let lock = NSLock()
    private var selected = "A"
    private var mode: ProxyMode = .rule
    let nodeType: String
    let groupType: String
    private let onSelect: (@Sendable () throws -> Void)?
    init(nodeType: String = "Direct", groupType: String = "Selector", onSelect: (@Sendable () throws -> Void)? = nil) {
        self.nodeType = nodeType; self.groupType = groupType; self.onSelect = onSelect
    }
    func control(_ request: CoreControlRequest) throws -> CoreControlReply {
        try lock.withLock {
            let summary = ProxyGroupSummary(name: "Choice", type: groupType, selected: selected,
                                            selectable: groupType == "Selector", memberCount: 2)
            switch request.command {
            case .members:
                guard request.group == "Choice" else { throw CoreControlFailure.notFound }
                let all = ["A", "B"].filter { request.query == nil || $0.contains(request.query!) }
                let offset = request.offset ?? 0, limit = request.limit ?? 16
                guard offset <= all.count else { throw CoreControlFailure.invalidRequest }
                let names = Array(all.dropFirst(offset).prefix(limit))
                let next = offset + names.count < all.count ? offset + names.count : nil
                return CoreControlReply(members: ProxyMemberPage(group: summary,
                    items: names.map { ProxyMemberSummary(name: $0, type: nodeType) }, total: all.count, nextOffset: next))
            case .select:
                guard request.group == "Choice", ["A", "B"].contains(request.node ?? ""), groupType == "Selector" else { throw CoreControlFailure.notSelectable }
                selected = request.node!
                try onSelect?()
                return CoreControlReply(selection: ProxyGroupSummary(name: "Choice", type: groupType,
                    selected: selected, selectable: true, memberCount: 2))
            case .mode: return CoreControlReply(mode: mode)
            case .setMode: mode = request.mode!; return CoreControlReply(mode: mode)
            default: throw CoreControlFailure.invalidRequest
            }
        }
    }
    func stop() {}
}

struct PreselectionTests {
    private let yaml = Data("synthetic prepared".utf8)
    private var choice: RoutingNodeChoice { RoutingNodeChoice(node: "B", nodeType: "Direct", groupType: "Selector") }
    private func root() throws -> URL {
        let value = FileManager.default.temporaryDirectory.appendingPathComponent("velune-preselection-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: value, withIntermediateDirectories: true)
        return value
    }

    @Test func pendingAppliesOnceAndDoesNotReplayAfterLiveChoice() throws {
        let root = try root(); defer { try? FileManager.default.removeItem(at: root) }
        let id = UUID(), store = DeviceRoutingStore(container: root)
        let preparation = RoutingPreparationIdentity(sourceRevisionID: UUID(), yaml: yaml)
        _ = try store.queue(profileID: id, preparation: preparation, group: "Choice", choice: choice)
        _ = try store.queueMode(profileID: id, preparation: preparation, mode: .global)
        #expect(try store.read(profileID: id)?.choices.isEmpty == true)
        let core = PreselectionCore(), runtime = DeviceRoutingRuntime(core: core, store: store, profileID: id, preparation: preparation)
        #expect(runtime.restoration?.preselection?.appliedChoices == 1)
        #expect(runtime.restoration?.preselection?.modeApplied == true)
        #expect(try store.pendingIntent(profileID: id) == nil)
        #expect(try store.read(profileID: id)?.choices["Choice"] == "B")
        _ = try runtime.control(CoreControlRequest(.select, group: "Choice", node: "A"))
        runtime.stop()
        let restartedCore = PreselectionCore()
        let restarted = DeviceRoutingRuntime(core: restartedCore, store: store, profileID: id, preparation: preparation)
        #expect(try restartedCore.control(CoreControlRequest(.members, group: "Choice")).members?.group.selected == "A")
        #expect(try restarted.control(CoreControlRequest(.mode)).mode == .global)
        #expect(restarted.restoration?.preselection == nil)
        restarted.stop()
    }

    @Test func sourceRevisionAndCompiledDigestMustBothMatch() throws {
        let root = try root(); defer { try? FileManager.default.removeItem(at: root) }
        let id = UUID(), sourceRevision = UUID(), store = DeviceRoutingStore(container: root)
        let preparation = RoutingPreparationIdentity(sourceRevisionID: sourceRevision, yaml: yaml)
        let queued = try store.queue(profileID: id, preparation: preparation, group: "Choice", choice: choice)
        for wrong in [RoutingPreparationIdentity(sourceRevisionID: UUID(), yaml: yaml),
                      RoutingPreparationIdentity(sourceRevisionID: sourceRevision, yaml: Data("changed resource".utf8))] {
            let core = PreselectionCore(), runtime = DeviceRoutingRuntime(core: core, store: store, profileID: id, preparation: wrong)
            #expect(runtime.restoration?.preselection?.stale == true)
            #expect(try store.pendingIntent(profileID: id)?.id == queued.id)
            #expect(try core.control(CoreControlRequest(.members, group: "Choice")).members?.group.selected == "A")
            runtime.stop()
        }
    }

    @Test func changedProtocolOrAutomaticGroupCannotBePreselected() throws {
        for core in [PreselectionCore(nodeType: "Trojan"), PreselectionCore(groupType: "URLTest")] {
            let root = try root(); defer { try? FileManager.default.removeItem(at: root) }
            let id = UUID(), store = DeviceRoutingStore(container: root), context = RoutingPreparationIdentity(sourceRevisionID: UUID(), yaml: yaml)
            _ = try store.queue(profileID: id, preparation: context, group: "Choice", choice: choice)
            let runtime = DeviceRoutingRuntime(core: core, store: store, profileID: id, preparation: context)
            #expect(runtime.restoration?.preselection?.remainingChoices == 1)
            #expect(try store.read(profileID: id)?.choices.isEmpty == true)
            #expect(try store.pendingIntent(profileID: id)?.selections["Choice"] == choice)
            runtime.stop()
        }
    }

    @Test func legacyRecordMigratesWithoutLosingPreferencesAndOldClearCannotDeleteNewIntent() throws {
        let root = try root(); defer { try? FileManager.default.removeItem(at: root) }
        let id = UUID(), store = DeviceRoutingStore(container: root)
        let directory = root.appendingPathComponent("device-routing")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let old = ["schemaVersion": 1, "profileID": id.uuidString,
                   "preferences": ["mode": "direct", "choices": ["Choice": "A"]]] as [String: Any]
        try JSONSerialization.data(withJSONObject: old).write(to: directory.appendingPathComponent(id.uuidString + ".json"))
        let context = RoutingPreparationIdentity(sourceRevisionID: UUID(), yaml: yaml)
        let first = try store.queue(profileID: id, preparation: context, group: "Choice", choice: choice)
        let second = try store.queueMode(profileID: id, preparation: context, mode: .global)
        #expect(try store.read(profileID: id)?.mode == .direct)
        #expect(throws: DeviceRoutingStoreError.self) { try store.clearPending(profileID: id, expectedID: first.id) }
        #expect(try store.pendingIntent(profileID: id)?.id == second.id)
        try store.clearPending(profileID: id, expectedID: second.id)
        #expect(try store.read(profileID: id)?.choices["Choice"] == "A")
        let encoded = try JSONSerialization.jsonObject(with: Data(contentsOf: directory.appendingPathComponent(id.uuidString + ".json"))) as? [String: Any]
        #expect(encoded?["schemaVersion"] as? Int == 2)
    }

    @Test func concurrentHostAndExtensionTransactionsPreserveBothFields() async throws {
        let root = try root(); defer { try? FileManager.default.removeItem(at: root) }
        let id = UUID(), context = RoutingPreparationIdentity(sourceRevisionID: UUID(), yaml: yaml), value = choice
        let host = DeviceRoutingStore(container: root), extensionStore = DeviceRoutingStore(container: root)
        try await withThrowingTaskGroup(of: Void.self) { jobs in
            for index in 0..<15 {
                jobs.addTask { _ = try host.queue(profileID: id, preparation: context, group: "next-\(index)", choice: value) }
                jobs.addTask { try extensionStore.transaction(profileID: id) { $0.preferences.choices["live-\(index)"] = "A" } }
            }
            try await jobs.waitForAll()
        }
        #expect(try host.pendingIntent(profileID: id)?.selections.count == 15)
        #expect(try host.read(profileID: id)?.choices.count == 15)
    }

    @Test func laterLiveChoiceSupersedesPendingChoiceForSameGroup() throws {
        let root = try root(); defer { try? FileManager.default.removeItem(at: root) }
        let id = UUID(), store = DeviceRoutingStore(container: root)
        let preparation = RoutingPreparationIdentity(sourceRevisionID: UUID(), yaml: yaml)
        _ = try store.queue(profileID: id, preparation: preparation, group: "Choice", choice: choice)
        let runtime = DeviceRoutingRuntime(core: PreselectionCore(), store: store, profileID: id)
        #expect(runtime.restoration?.preselection?.stale == true)
        _ = try runtime.control(CoreControlRequest(.select, group: "Choice", node: "A"))
        #expect(try store.pendingIntent(profileID: id) == nil)
        #expect(try store.read(profileID: id)?.choices["Choice"] == "A")
        runtime.stop()
    }

    @Test func appliedButUnsavedIntentIsReportedAndRemainsQueuedForRecovery() throws {
        let root = try root()
        let directory = root.appendingPathComponent("device-routing")
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
            try? FileManager.default.removeItem(at: root)
        }
        let id = UUID(), store = DeviceRoutingStore(container: root)
        let context = RoutingPreparationIdentity(sourceRevisionID: UUID(), yaml: yaml)
        let queued = try store.queue(profileID: id, preparation: context, group: "Choice", choice: choice)
        let core = PreselectionCore(onSelect: {
            try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: directory.path)
        })
        let runtime = DeviceRoutingRuntime(core: core, store: store, profileID: id, preparation: context)
        #expect(runtime.restoration?.storageUnavailable == true)
        #expect(runtime.restoration?.preselection?.appliedChoices == 1)
        #expect(try core.control(CoreControlRequest(.members, group: "Choice")).members?.group.selected == "B")
        #expect(try store.pendingIntent(profileID: id)?.id == queued.id)
        #expect(try store.read(profileID: id)?.choices.isEmpty == true)
        runtime.stop()
    }

    @Test func lockCoordinatesWithIndependentProcessAndTimesOut() throws {
        let root = try root(); defer { try? FileManager.default.removeItem(at: root) }
        let id = UUID(), store = DeviceRoutingStore(container: root)
        try store.save(DeviceRoutingPreferences(mode: .rule), profileID: id)
        let child = Process(), input = Pipe(), output = Pipe()
        child.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        child.arguments = ["-c", "import fcntl,sys; f=open(sys.argv[1],'r+'); fcntl.flock(f,fcntl.LOCK_EX); print('locked',flush=True); sys.stdin.buffer.read(1)",
                          root.appendingPathComponent("device-routing/.coordination.lock").path]
        child.standardInput = input; child.standardOutput = output
        try child.run()
        defer {
            try? input.fileHandleForWriting.write(contentsOf: Data([1]))
            try? input.fileHandleForWriting.close()
            child.waitUntilExit()
        }
        #expect(output.fileHandleForReading.readData(ofLength: 7) == Data("locked\n".utf8))
        #expect(throws: DeviceRoutingStoreError.self) { try store.save(DeviceRoutingPreferences(mode: .direct), profileID: id) }
        #expect(try store.read(profileID: id)?.mode == .rule)
    }
}
