import Foundation
import Testing
@testable import VeluneConfiguration

struct SubscriptionAutoUpdateTests {
    @Test func defaultsMatchClashMiAndClampBounds() {
        let defaults = SubscriptionUpdatePolicy()
        #expect(defaults.enabled)
        #expect(defaults.intervalMinutes == 1440)
        #expect(defaults.preferServerInterval)
        #expect(defaults.trigger == .onAppActiveAndConnect)
        #expect(defaults.effectiveIntervalSeconds == 86_400)

        let low = SubscriptionUpdatePolicy(intervalMinutes: 1, serverIntervalHours: 0)
        #expect(low.clampedIntervalMinutes == 5)
        #expect(low.serverIntervalHours == 1)

        let high = SubscriptionUpdatePolicy(intervalMinutes: 999_999, serverIntervalHours: 99_999)
        #expect(high.clampedIntervalMinutes == 525_600)
        #expect(high.serverIntervalHours == 8760)
    }

    @Test func serverIntervalAndTriggerAndCooldownBehaveCorrectly() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let sixHoursAgo = now.addingTimeInterval(-6 * 3600)
        let twoHoursAgo = now.addingTimeInterval(-2 * 3600)

        var policy = SubscriptionUpdatePolicy(intervalMinutes: 1440, preferServerInterval: true, serverIntervalHours: 4)
        #expect(policy.effectiveIntervalSeconds == 4 * 3600)
        #expect(policy.isDue(lastUpdatedAt: sixHoursAgo, now: now, isConnected: false))
        #expect(!policy.isDue(lastUpdatedAt: twoHoursAgo, now: now, isConnected: true))

        policy.preferServerInterval = false
        #expect(policy.effectiveIntervalSeconds == 24 * 3600)
        #expect(!policy.isDue(lastUpdatedAt: sixHoursAgo, now: now, isConnected: true))

        policy.preferServerInterval = true
        policy.trigger = .onlyWhenConnected
        #expect(!policy.isDue(lastUpdatedAt: sixHoursAgo, now: now, isConnected: false))
        #expect(policy.isDue(lastUpdatedAt: sixHoursAgo, now: now, isConnected: true))

        policy.lastFailedAt = now.addingTimeInterval(-10 * 60)
        #expect(!policy.isDue(lastUpdatedAt: sixHoursAgo, now: now, isConnected: true))
        policy.lastFailedAt = now.addingTimeInterval(-31 * 60)
        #expect(policy.isDue(lastUpdatedAt: sixHoursAgo, now: now, isConnected: true))

        policy.trigger = .manualOnly
        #expect(!policy.isDue(lastUpdatedAt: sixHoursAgo, now: now, isConnected: true))
        #expect(policy.nextUpdateDate(lastUpdatedAt: sixHoursAgo) == nil)
    }

    @Test func scheduleStorePersistsAndPrunesPolicies() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let kept = UUID()
        let removed = UUID()

        let store = SubscriptionUpdateScheduleStore(root: root)
        try await store.setPolicy(SubscriptionUpdatePolicy(intervalMinutes: 360, trigger: .onlyWhenConnected), for: kept)
        try await store.recordServerInterval(12, for: kept)
        try await store.recordFailure(at: Date(timeIntervalSince1970: 1_800_000_000), for: removed)

        let reloaded = SubscriptionUpdateScheduleStore(root: root)
        let keptPolicy = await reloaded.policy(for: kept)
        #expect(keptPolicy.intervalMinutes == 360)
        #expect(keptPolicy.serverIntervalHours == 12)
        #expect(keptPolicy.trigger == .onlyWhenConnected)
        #expect(await reloaded.policy(for: removed).lastFailedAt != nil)

        try await reloaded.prune(validProfileIDs: [kept])
        #expect(await reloaded.allPolicies().keys.count == 1)
        #expect(await reloaded.policy(for: removed).lastFailedAt == nil)
    }

    @Test func manualIntervalOverridesServerIntervalAndOutcomePersists() async throws {
        var policy = SubscriptionUpdatePolicy(intervalMinutes: 1440, preferServerInterval: true, serverIntervalHours: 24)
        #expect(policy.effectiveIntervalDescription == "遵循订阅返回周期：每 24 小时")

        policy = policy.applyingManualInterval(360)
        #expect(!policy.preferServerInterval)
        #expect(policy.intervalMinutes == 360)
        #expect(policy.effectiveIntervalSeconds == 6 * 3600)
        #expect(policy.effectiveIntervalDescription == "每 6 小时")

        // 向后兼容缺少 lastCheckedAt / lastOutcome 字段的旧版 JSON。
        let legacyJSON = Data("""
        {"enabled":true,"intervalMinutes":720,"preferServerInterval":false,"trigger":"appAndConnect"}
        """.utf8)
        let decoded = try JSONDecoder().decode(SubscriptionUpdatePolicy.self, from: legacyJSON)
        #expect(decoded.intervalMinutes == 720)
        #expect(decoded.lastCheckedAt == nil)
        #expect(decoded.lastOutcome == nil)

        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let id = UUID()
        let store = SubscriptionUpdateScheduleStore(root: root)
        let failedAt = Date(timeIntervalSince1970: 1_800_000_000)
        try await store.recordCheckOutcome("failed", at: failedAt, for: id)
        var saved = await store.policy(for: id)
        #expect(saved.lastOutcome == "failed")
        #expect(saved.lastOutcomeTitle == "检查失败，稍后重试")
        #expect(saved.lastFailedAt == failedAt)
        #expect(saved.lastCheckedAt == failedAt)

        let updatedAt = failedAt.addingTimeInterval(3600)
        try await store.recordCheckOutcome("updated", at: updatedAt, for: id)
        saved = await store.policy(for: id)
        #expect(saved.lastOutcome == "updated")
        #expect(saved.lastOutcomeTitle == "已更新")
        #expect(saved.lastFailedAt == nil)
        #expect(saved.lastCheckedAt == updatedAt)

        try await store.recordCheckOutcome("unrecognized-secret", at: updatedAt, for: id)
        #expect(await store.policy(for: id).lastOutcome == "updated")
    }
}
