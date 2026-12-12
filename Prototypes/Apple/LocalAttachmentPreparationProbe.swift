import Foundation

private actor LocalAttachmentProbeFetcher: ResourceFetching {
    private var block = false
    private var held: CheckedContinuation<Void, Never>?
    private var waiter: CheckedContinuation<Void, Never>?
    private(set) var calls = 0
    var failing = false
    func fail(_ value: Bool) { failing = value }
    func blockNext() { block = true }
    func waitUntilHeld() async { if held != nil { return }; await withCheckedContinuation { waiter = $0 } }
    func release() { held?.resume(); held = nil }
    func fetchResource(_ url: URL, headers: [String: [String]], maximumSize: Int) async throws -> Data {
        calls += 1
        if block { block = false; await withCheckedContinuation { held = $0; waiter?.resume(); waiter = nil } }
        try Task.checkCancellation()
        guard !failing, url.host == "example.invalid" else { throw ResourcePreparationError.invalidResource }
        return Data("payload: ['+.remote.velune.test']\n".utf8)
    }
}
private struct LocalAttachmentProbeError: Error { let stage: String }

enum LocalAttachmentPreparationProbe {
    static func verify() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("velune-local-input-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        var stage = "初始化"
        do {
            let fetcher = LocalAttachmentProbeFetcher()
            let validator = try CoreProfileValidator(directory: root.appendingPathComponent("validation"), fetcher: fetcher)
            let library = try ProfileLibrary(root: root.appendingPathComponent("library"),
                secrets: KeychainProfileSecrets(service: "dev.velune.prototype.local-attachments"), fetcher: SubscriptionDownloader(), validator: validator)
            let source = Data("""
            mode: rule
            proxy-providers:
              nodes: {type: file, path: ./nodes.yaml}
            proxy-groups:
              - {name: Choice, type: select, use: [nodes]}
            rule-providers:
              local: {type: file, path: ./rules/../rules/local.yaml, behavior: domain}
              alias: {type: file, path: rules/./local.yaml, behavior: domain}
              text: {type: file, path: ./shared.txt, format: text, behavior: domain}
              remote: {type: http, url: https://example.invalid/remote, behavior: domain}
            rules: ["RULE-SET,local,Choice", "RULE-SET,alias,DIRECT", "RULE-SET,text,DIRECT", "RULE-SET,remote,DIRECT", "MATCH,Choice"]
            dns:
              enable: true
              enhanced-mode: redir-host
              nameserver: [127.0.0.1]
            """.utf8)
            stage = "显式延后准备导入"
            do { _ = try await library.importLocal(name: "Strict pending", content: source); throw LocalAttachmentProbeError(stage: stage) }
            catch ResourcePreparationError.missingAttachment {}
            let deferred = try await library.importLocal(name: "Explicit deferred", content: source, allowUnpreparedResources: true)
            guard try await library.content(for: deferred.id) == source else { throw LocalAttachmentProbeError(stage: stage) }
            _ = try await library.remove(deferred.id)
            stage = "资源型编辑与订阅更新"
            try await DeferredResourceUpdateProbe.verify(root: root.appendingPathComponent("deferred-updates"))
            stage = "实际离线恢复"
            let originalID = UUID()
            let document = LibrarySyncDocument(schemaVersion: 1, profileID: originalID, name: "File resources", source: .local,
                sourceRevisionID: UUID(), yaml: source, subscriptionURL: nil, order: 0, collection: NodeCollectionSnapshot(profileID: originalID))
            let restored = try await library.restoreBackup(BackupRestoreRequest(archive: BackupArchive(profiles: [document]), selectedIDs: [originalID]))
            guard let profileID = restored.profileIDs.first, restored.needsPreparation == [profileID], await fetcher.calls == 0,
                  let record = try await library.records().first(where: { $0.id == profileID }) else { throw LocalAttachmentProbeError(stage: stage) }
            let preparedRoot = root.appendingPathComponent("prepared")
            let service = try PreparedConfigurationService(library: library, directory: preparedRoot, fetcher: fetcher)
            let initialChanges = try await library.pendingSyncChanges()
            stage = "实际声明与缺失"
            let inventory = try await service.localResourceInventory(profileID: profileID, expectedSourceRevision: record.revisionID)
            guard inventory.requirements.count == 4, inventory.missing.count == 4,
                  let nodes = inventory.requirements.first(where: { $0.name == "nodes" }),
                  let local = inventory.requirements.first(where: { $0.name == "local" }),
                  let text = inventory.requirements.first(where: { $0.name == "text" }),
                  inventory.requirements.filter({ $0.relativePath == "rules/local.yaml" }).count == 2 else { throw LocalAttachmentProbeError(stage: stage) }
            let binding = inventory.state.binding
            do { _ = try await service.prepareProfile(profileID); throw LocalAttachmentProbeError(stage: stage) }
            catch ProfileResourceFailure.missingAttachment {}
            guard await fetcher.calls == 0 else { throw LocalAttachmentProbeError(stage: stage) }
            stage = "部分附件"
            let rules = SnapshotResource(filename: local.id, content: Data("payload: ['+.first.velune.test']\n".utf8))
            let partial = try await service.saveLocalResources([rules], binding: binding, replacing: nil)
            guard partial.missing.count == 2, await fetcher.calls == 0 else { throw LocalAttachmentProbeError(stage: stage) }
            do { _ = try await service.prepareProfile(profileID); throw LocalAttachmentProbeError(stage: stage) }
            catch ProfileResourceFailure.missingAttachment {}
            stage = "完整附件与首次准备"
            let nodeFile = SnapshotResource(filename: nodes.id, content: Data("proxies: [{name: Local-A, type: direct}]\n".utf8))
            let textFile = SnapshotResource(filename: text.id, content: Data("# synthetic\n+.text.velune.test\n".utf8))
            let files = [nodeFile,rules,textFile]
            var complete = try await service.saveLocalResources(files, binding: binding, replacing: partial.state.storedRevisionID)
            stage = "单项替换共享路径并保留其他输入"
            guard let alias = inventory.requirements.first(where: { $0.name == "alias" }) else { throw LocalAttachmentProbeError(stage: stage) }
            complete = try await service.saveLocalResource(SnapshotResource(filename: alias.id, content: rules.content),
                binding: binding, replacing: complete.state.storedRevisionID)
            guard complete.state.files.count == 3, complete.state.files.contains(where: { $0.resourceID == nodes.id }),
                  complete.state.files.contains(where: { $0.resourceID == text.id }),
                  complete.state.files.contains(where: { $0.resourceID == alias.id }),
                  !complete.state.files.contains(where: { $0.resourceID == local.id }) else { throw LocalAttachmentProbeError(stage: stage) }
            guard complete.missing.isEmpty, await fetcher.calls == 0 else { throw LocalAttachmentProbeError(stage: stage) }
            let first = try await service.prepareProfile(profileID)
            guard first.profile.localAttachmentRevisionID == complete.state.matchingRevisionID,
                  first.profile.snapshot.resources.count == 5,
                  first.profile.catalog?.groups.first(where: { $0.name == "Choice" })?.members.first?.name == "Local-A" else { throw LocalAttachmentProbeError(stage: stage) }
            let count = await fetcher.calls
            let reopened = try PreparedConfigurationService(library: library, directory: preparedRoot, fetcher: fetcher)
            guard try await reopened.cachedProfile(profileID)?.snapshot == first.profile.snapshot,
                  try await service.prepareProfile(profileID).profile.snapshot == first.profile.snapshot,
                  await fetcher.calls == count else { throw LocalAttachmentProbeError(stage: stage) }
            let resourceInventory = try await service.resourceInventory(profileID: profileID, expectedSourceRevision: record.revisionID)
            guard let preparedID = resourceInventory.preparedRevisionID else { throw LocalAttachmentProbeError(stage: stage) }
            let oldBinding = PreparedRuleBinding(profileID: profileID, sourceRevisionID: record.revisionID, preparedRevisionID: preparedID)
            guard try await service.readPreparedRules(oldBinding, query: ResourceRuleQuery(providerID: local.id)).page?.memberTotal == 1 else { throw LocalAttachmentProbeError(stage: stage) }
            let active = SnapshotStore(container: root.appendingPathComponent("active"))
            try await active.saveCandidate(first.profile.snapshot); try await active.activate(first.profile.snapshot.revisionID)
            stage = "替换使旧缓存和成员失效"
            let nextRule = SnapshotResource(filename: local.id, content: Data("payload: ['+.second.velune.test', '+.third.velune.test']\n".utf8))
            let updated = try await service.saveLocalResources([nodeFile,nextRule,textFile], binding: binding, replacing: complete.state.storedRevisionID)
            guard try await service.cachedProfile(profileID) == nil,
                  try await service.resourceInventory(profileID: profileID, expectedSourceRevision: record.revisionID).preparedRevisionID == nil else { throw LocalAttachmentProbeError(stage: stage) }
            do { _ = try await service.readPreparedRules(oldBinding, query: ResourceRuleQuery(providerID: local.id)); throw LocalAttachmentProbeError(stage: stage) }
            catch ProfileResourceFailure.preparationChanged {}
            stage = "过期保存不取消有效准备"
            await fetcher.blockNext()
            let valid = Task { try await service.refreshResources(profileID: profileID, expectedSourceRevision: record.revisionID) }
            await fetcher.waitUntilHeld()
            do {
                _ = try await service.saveLocalResources(files, binding: binding, replacing: complete.state.storedRevisionID)
                await fetcher.release(); _ = try? await valid.value; throw LocalAttachmentProbeError(stage: stage)
            } catch ProfileResourceFailure.attachmentChanged {}
            await fetcher.release()
            let refreshed = try await valid.value
            guard refreshed.entries.first(where: { $0.id == local.id })?.descriptor.preparedPayloadCount == 2 else { throw LocalAttachmentProbeError(stage: stage) }
            stage = "准备期间换附件拒绝迟到发布"
            await fetcher.blockNext()
            let obsolete = Task { try await service.refreshResources(profileID: profileID, expectedSourceRevision: record.revisionID) }
            await fetcher.waitUntilHeld()
            let third = try await service.saveLocalResources(files, binding: binding, replacing: updated.state.storedRevisionID)
            await fetcher.release()
            do { _ = try await obsolete.value; throw LocalAttachmentProbeError(stage: stage) }
            catch ProfileResourceFailure.cancelled {} catch ProfileResourceFailure.attachmentChanged {}
            guard try await service.cachedProfile(profileID) == nil else { throw LocalAttachmentProbeError(stage: stage) }
            let latest = try await service.prepareProfile(profileID)
            guard latest.profile.localAttachmentRevisionID == third.state.matchingRevisionID else { throw LocalAttachmentProbeError(stage: stage) }
            stage = "同附件失败保留与输入损坏"
            await fetcher.fail(true)
            do { _ = try await service.refreshResources(profileID: profileID, expectedSourceRevision: record.revisionID); throw LocalAttachmentProbeError(stage: stage) }
            catch ProfileResourceFailure.invalidResource {}
            guard try await service.cachedProfile(profileID)?.snapshot == latest.profile.snapshot else { throw LocalAttachmentProbeError(stage: stage) }
            await fetcher.fail(false)
            guard let inputID = third.state.matchingRevisionID else { throw LocalAttachmentProbeError(stage: stage) }
            let inputFile = preparedRoot.appendingPathComponent("attachments/objects").appendingPathComponent(inputID.uuidString).appendingPathComponent(nodeFile.filename)
            try Data("corrupt input".utf8).write(to: inputFile)
            do { _ = try await service.refreshResources(profileID: profileID, expectedSourceRevision: record.revisionID); throw LocalAttachmentProbeError(stage: stage) }
            catch ProfileResourceFailure.invalidResource {}
            guard try await service.cachedProfile(profileID)?.snapshot == latest.profile.snapshot else { throw LocalAttachmentProbeError(stage: stage) }
            stage = "修复与受控移除"
            let repaired = try await service.saveLocalResource(nodeFile, binding: binding, replacing: third.state.storedRevisionID)
            guard repaired.state.files.count == 3 else { throw LocalAttachmentProbeError(stage: stage) }
            guard let repairID = repaired.state.matchingRevisionID else { throw LocalAttachmentProbeError(stage: stage) }
            _ = try await service.prepareProfile(profileID)
            do { _ = try await service.removeLocalResources(binding: binding, expectedRevisionID: inputID); throw LocalAttachmentProbeError(stage: stage) }
            catch ProfileResourceFailure.attachmentChanged {}
            let removed = try await service.removeLocalResources(binding: binding, expectedRevisionID: repairID)
            guard removed.state.matchingRevisionID == nil, try await service.cachedProfile(profileID) == nil,
                  try await active.active() == first.profile.snapshot,
                  try await library.content(for: profileID) == source,
                  try await library.pendingSyncChanges() == initialChanges else { throw LocalAttachmentProbeError(stage: stage) }
            stage = "旧 file 缓存不能冒充已补齐附件"
            let legacyCache = PreparedProfileCache(root: preparedRoot.appendingPathComponent("cache"))
            let legacy = try await legacyCache.save(profileID: profileID, sourceRevisionID: record.revisionID, source: source,
                yaml: first.profile.snapshot.yaml, resources: first.profile.snapshot.resources, catalog: first.profile.catalog,
                catalogAvailability: first.profile.catalogAvailability)
            guard try await service.cachedProfile(profileID) == nil,
                  try await service.resourceInventory(profileID: profileID, expectedSourceRevision: record.revisionID).preparedRevisionID == nil else { throw LocalAttachmentProbeError(stage: stage) }
            let legacyBinding = PreparedRuleBinding(profileID: profileID, sourceRevisionID: record.revisionID, preparedRevisionID: legacy.snapshot.revisionID)
            do { _ = try await service.readPreparedRules(legacyBinding, query: ResourceRuleQuery(providerID: local.id)); throw LocalAttachmentProbeError(stage: stage) }
            catch ProfileResourceFailure.preparationChanged {}
            stage = "源版本隔离与删除"
            _ = try await service.saveLocalResources(files, binding: binding, replacing: nil)
            let edited = try await library.editLocal(profileID, content: Data("mode: direct\nrules: ['MATCH,DIRECT']\n".utf8))
            do { _ = try await service.saveLocalResources(files, binding: binding, replacing: nil); throw LocalAttachmentProbeError(stage: stage) }
            catch ProfileResourceFailure.sourceChanged {}
            let current = try await service.localResourceInventory(profileID: profileID, expectedSourceRevision: edited.revisionID)
            guard current.requirements.isEmpty, current.state.files.isEmpty, current.state.matchingRevisionID == nil,
                  try await service.cachedProfile(profileID) == nil else { throw LocalAttachmentProbeError(stage: stage) }
            _ = try await library.remove(profileID); try await service.remove(profileID)
            let pointers = preparedRoot.appendingPathComponent("attachments/pointers")
            guard try FileManager.default.contentsOfDirectory(atPath: pointers.path).isEmpty else { throw LocalAttachmentProbeError(stage: stage) }
            stage = "冻结配置的实际核心"
            let runtime = try PacketRuntime(configuration: first.profile.snapshot.yaml, directory: root.appendingPathComponent("runtime"), outboundInterface: "")
            defer { runtime.stop() }
            guard try runtime.control(CoreControlRequest(.members, group: "Choice")).members?.items.first?.name == "Local-A" else { throw LocalAttachmentProbeError(stage: stage) }
        } catch let error as LocalAttachmentProbeError { throw error }
        catch { throw LocalAttachmentProbeError(stage: stage) }
    }
    static func run() async -> String {
        do { try await verify(); return "本地附件、资源型更新、版本缓存、替换移除及迟到隔离通过" }
        catch let error as LocalAttachmentProbeError { return "本地附件准备验证失败（\(error.stage)）" }
        catch { return "本地附件准备验证失败" }
    }
}
