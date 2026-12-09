import Foundation

enum RoutingStartupRestorer {
    static func restore(core: any RuntimeCoreControlling, store: DeviceRoutingStore,
                        profileID: UUID, preparation: RoutingPreparationIdentity?) -> RoutingRestoration? {
        var result: RoutingRestoration?
        do {
            return try store.transaction(profileID: profileID) { state in
                guard state.preferences.mode != nil || !state.preferences.choices.isEmpty || state.pending != nil else { return nil }
                var restored = 0, unavailable = 0, modeUnavailable = false
                if let mode = state.preferences.mode {
                    do { try applyMode(mode, core: core) } catch { modeUnavailable = true }
                }
                for (group, node) in state.preferences.choices.sorted(by: { $0.key < $1.key }) {
                    do { try applyChoice(group: group, node: node, core: core); restored += 1 }
                    catch { unavailable += 1 }
                }
                var pendingReport: PreselectionRestoration?
                if var pending = state.pending {
                    if pending.preparation != preparation {
                        pendingReport = PreselectionRestoration(remainingChoices: pending.selections.count, stale: true)
                    } else {
                        var applied = 0, modeApplied = false
                        for (group, choice) in pending.selections.sorted(by: { $0.key < $1.key }) {
                            do {
                                guard try matches(group: group, choice: choice, core: core) else { continue }
                                try applyChoice(group: group, node: choice.node, core: core)
                                state.preferences.choices[group] = choice.node
                                pending.selections.removeValue(forKey: group)
                                applied += 1
                            } catch { continue }
                        }
                        if let mode = pending.mode {
                            do {
                                try applyMode(mode, core: core)
                                state.preferences.mode = mode; pending.mode = nil; modeApplied = true
                            } catch { modeUnavailable = true }
                        }
                        pendingReport = PreselectionRestoration(appliedChoices: applied,
                            remainingChoices: pending.selections.count, modeApplied: modeApplied)
                        if applied > 0 || modeApplied { pending.id = UUID() }
                        state.pending = pending.isEmpty ? nil : pending
                    }
                }
                let report = RoutingRestoration(restoredChoices: restored, unavailableChoices: unavailable,
                    modeUnavailable: modeUnavailable, preselection: pendingReport)
                result = report
                return report
            }
        } catch {
            return RoutingRestoration(restoredChoices: result?.restoredChoices ?? 0,
                unavailableChoices: result?.unavailableChoices ?? 0, modeUnavailable: result?.modeUnavailable ?? false,
                storageUnavailable: true, preselection: result?.preselection)
        }
    }

    private static func applyMode(_ mode: ProxyMode, core: any RuntimeCoreControlling) throws {
        let request = CoreControlRequest(.setMode, mode: mode)
        try core.control(request).validate(for: request)
    }
    private static func applyChoice(group: String, node: String, core: any RuntimeCoreControlling) throws {
        let request = CoreControlRequest(.select, group: group, node: node)
        try core.control(request).validate(for: request)
    }
    private static func matches(group: String, choice: RoutingNodeChoice, core: any RuntimeCoreControlling) throws -> Bool {
        var offset = 0
        let query = choice.node.utf8.count <= 128 ? choice.node : nil
        while offset < 4096 {
            let request = CoreControlRequest(.members, group: group, query: query, offset: offset, limit: 32)
            let reply = try core.control(request)
            try reply.validate(for: request)
            guard let page = reply.members, page.group.selectable, page.group.type == choice.groupType else { return false }
            if page.items.contains(where: { $0.name == choice.node && $0.type == choice.nodeType }) { return true }
            guard let next = page.nextOffset else { return false }
            offset = next
        }
        return false
    }
}
