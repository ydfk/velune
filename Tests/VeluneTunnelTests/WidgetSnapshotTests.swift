import Foundation
import Testing
@testable import VeluneTunnel

struct WidgetSnapshotTests {
    @Test func roundTripsWidgetSnapshotWithoutSensitiveFields() throws {
        let container = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: container) }

        let snapshot = VeluneWidgetSnapshot(
            phase: "connected",
            profileName: "合成配置",
            mode: "rule",
            primaryGroup: "节点选择",
            primaryNode: "香港节点",
            updatedAt: Date(timeIntervalSince1970: 1_800_000_000)
        )
        VeluneWidgetStore.save(snapshot, in: container)
        let loaded = VeluneWidgetStore.load(in: container)
        #expect(loaded == snapshot)
        #expect(loaded?.isConnected == true)
        #expect(loaded?.statusTitle == "已连接")
        #expect(loaded?.modeTitle == "规则")
        #expect(loaded?.showsDisconnectAction == true)
        #expect(loaded?.isConnecting == false)
        #expect(loaded?.isDisconnecting == false)
    }

    @Test func mapsTransitionalPhasesForWidgetActions() {
        let connecting = VeluneWidgetSnapshot(phase: "connecting")
        #expect(connecting.isConnecting == true)
        #expect(connecting.isDisconnecting == false)
        #expect(connecting.showsDisconnectAction == true)
        #expect(connecting.statusTitle == "连接中")

        let disconnecting = VeluneWidgetSnapshot(phase: "disconnecting")
        #expect(disconnecting.isConnecting == false)
        #expect(disconnecting.isDisconnecting == true)
        #expect(disconnecting.showsDisconnectAction == false)
        #expect(disconnecting.statusTitle == "断开中")

        let failed = VeluneWidgetSnapshot(phase: "failed")
        #expect(failed.showsDisconnectAction == false)
        #expect(failed.statusTitle == "连接失败")
    }

    @Test func truncatesLongDisplayNamesSafely() {
        let long = String(repeating: "A", count: 120)
        let snapshot = VeluneWidgetSnapshot(phase: "disconnected", profileName: long, mode: "direct", primaryGroup: long, primaryNode: long)
        #expect(snapshot.profileName?.count == 64)
        #expect(snapshot.primaryGroup?.count == 64)
        #expect(snapshot.primaryNode?.count == 64)
        #expect(snapshot.statusTitle == "未连接")
        #expect(snapshot.modeTitle == "直连")
    }
}
