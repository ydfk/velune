import Foundation

actor OfflinePreselectionService: RoutingModeProviding {
    private let preparations: PreparedConfigurationService
    private let store: DeviceRoutingStore

    init(preparations: PreparedConfigurationService, container: URL) {
        self.preparations = preparations; store = DeviceRoutingStore(container: container)
    }
    func pending(_ profileID: UUID) throws -> PendingRoutingIntent? { try store.pendingIntent(profileID: profileID) }
    func clear(_ profileID: UUID, expectedID: UUID) throws { try store.clearPending(profileID: profileID, expectedID: expectedID) }

    func preferences(_ profileID: UUID) throws -> DeviceRoutingPreferences? {
        try store.read(profileID: profileID)
    }

    func queueMode(_ profileID: UUID, preparation: RoutingPreparationIdentity, mode: ProxyMode) async throws -> PendingRoutingIntent {
        guard let prepared = try await preparations.cachedProfile(profileID), prepared.catalog != nil,
              RoutingPreparationIdentity(sourceRevisionID: prepared.sourceRevisionID, yaml: prepared.snapshot.yaml) == preparation
        else { throw DeviceRoutingStoreError.staleIntent }
        try Task.checkCancellation()
        return try store.queueMode(profileID: profileID, preparation: preparation, mode: mode)
    }

    func queue(_ profileID: UUID, preparation: RoutingPreparationIdentity, group: String, node: String) async throws -> PendingRoutingIntent {
        guard let prepared = try await preparations.cachedProfile(profileID),
              RoutingPreparationIdentity(sourceRevisionID: prepared.sourceRevisionID, yaml: prepared.snapshot.yaml) == preparation,
              let selectedGroup = prepared.catalog?.groups.first(where: { $0.name == group }), selectedGroup.selectable,
              let member = selectedGroup.members.first(where: { $0.name == node }) else { throw DeviceRoutingStoreError.staleIntent }
        try Task.checkCancellation()
        let choice = RoutingNodeChoice(node: member.name, nodeType: member.type, groupType: selectedGroup.type)
        return try store.queue(profileID: profileID, preparation: preparation, group: group, choice: choice)
    }
}
