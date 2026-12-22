import XCTest

final class ConfigurationJourneyTests: XCTestCase {
    @MainActor func testImportPersistsAcrossRelaunchAndCanBeDeleted() throws {
        let app = XCUIApplication()
        app.launchEnvironment["VELUNE_UI_TEST_ROOT"] = UUID().uuidString
        app.launchArguments = ["-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        app.launch()
        let importButton = app.buttons["import-profile"].firstMatch
        XCTAssertTrue(importButton.waitForExistence(timeout: 15))
        importButton.tap()
        let method = app.segmentedControls["import-method"]
        XCTAssertTrue(method.waitForExistence(timeout: 5))
        method.buttons["文本"].tap()
        let name = app.textFields["import-name"]
        name.tap()
        name.typeText("Device local")
        let editor = app.textViews["import-yaml"]
        editor.tap()
        editor.typeText("mode: rule\nrules:\n  - MATCH,DIRECT\n")
        app.buttons["import-confirm"].tap()
        XCTAssertTrue(app.tabBars.buttons["配置"].waitForExistence(timeout: 15))
        app.tabBars.buttons["配置"].tap()
        let row = app.staticTexts["Device local"].firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        let imported = XCTAttachment(screenshot: app.screenshot())
        imported.name = "iPhone configuration imported"
        imported.lifetime = .keepAlways
        add(imported)
        app.terminate()
        app.launch()
        app.tabBars.buttons["配置"].tap()
        XCTAssertTrue(app.staticTexts["Device local"].firstMatch.waitForExistence(timeout: 10))
        let link = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "profile-row-")).firstMatch
        if link.exists { link.swipeLeft() } else { app.staticTexts["Device local"].firstMatch.swipeLeft() }
        let delete = app.buttons["删除"].exists ? app.buttons["删除"] : app.buttons["Delete"]
        XCTAssertTrue(delete.waitForExistence(timeout: 5))
        delete.tap()
        XCTAssertTrue(app.staticTexts["还没有配置"].waitForExistence(timeout: 10))
    }
}

extension ConfigurationJourneyTests {
    @MainActor func testSyntheticCoreNodeChoiceAndModeAcknowledgement() throws {
        let app = XCUIApplication()
        app.launchEnvironment["VELUNE_UI_TEST_ROOT"] = UUID().uuidString
        app.launchEnvironment["VELUNE_UI_TEST_NODES"] = "1"
        app.launch()
        let tab = app.tabBars.buttons["代理"]
        XCTAssertTrue(tab.waitForExistence(timeout: 15))
        tab.tap()
        XCTAssertTrue(app.staticTexts["合成配置测试，不建立系统隧道。"].waitForExistence(timeout: 10))
        let mode = app.buttons["proxy-mode"]
        XCTAssertTrue(mode.waitForExistence(timeout: 5))
        mode.tap()
        app.buttons["全局"].tap()
        XCTAssertTrue(mode.waitForExistence(timeout: 5))
        XCTAssertTrue(mode.label.contains("全局") || (mode.value as? String)?.contains("全局") == true)
        try reveal(app.staticTexts["Choice"], in: app)
        app.staticTexts["Choice"].tap()
        let node = app.buttons["选择 B"]
        try reveal(node, in: app)
        XCTAssertTrue(node.exists)
        node.tap()
        // 对齐 Clash Mi：底部弹窗选中节点后自动收起，并同步更新策略组当前节点摘要。
        let choiceRow = app.buttons["group-row-Choice"]
        XCTAssertTrue(choiceRow.waitForExistence(timeout: 8))
        let rowUpdated = NSPredicate(format: "label CONTAINS %@", "B")
        expectation(for: rowUpdated, evaluatedWith: choiceRow)
        waitForExpectations(timeout: 10)
        choiceRow.tap()
        let selected = app.descendants(matching: .any)["current-node"].firstMatch
        try reveal(selected, in: app, upward: false, needsHitTarget: false)
        let acknowledged = NSPredicate(format: "value == %@", "B")
        expectation(for: acknowledged, evaluatedWith: selected)
        waitForExpectations(timeout: 10)
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "Synthetic core choice B acknowledged"
        screenshot.lifetime = .keepAlways
        add(screenshot)
        let favorite = app.buttons["收藏 B"]
        try reveal(favorite, in: app)
        XCTAssertTrue(favorite.exists)
        favorite.tap()
        XCTAssertTrue(app.buttons["取消收藏 B"].waitForExistence(timeout: 5))
        app.buttons["关闭"].tap()
        try reveal(app.staticTexts["收藏"], in: app, needsHitTarget: false)
        XCTAssertTrue(app.staticTexts["收藏"].exists)
        let groupRow = app.buttons["group-row-Choice"]
        try reveal(groupRow, in: app)
        XCTAssertTrue(groupRow.exists)
        groupRow.press(forDuration: 1)
        let pin = app.buttons["固定策略组"]
        XCTAssertTrue(pin.waitForExistence(timeout: 5))
        pin.tap()
        try reveal(app.staticTexts["固定"], in: app, needsHitTarget: false)
        XCTAssertTrue(app.staticTexts["固定"].exists)
        app.terminate()
        app.launch()
        XCTAssertTrue(app.tabBars.buttons["代理"].waitForExistence(timeout: 15))
        app.tabBars.buttons["代理"].tap()
        let restoredMode = app.buttons["proxy-mode"]
        let global = NSPredicate(format: "label CONTAINS %@ OR value CONTAINS %@", "全局", "全局")
        expectation(for: global, evaluatedWith: restoredMode)
        waitForExpectations(timeout: 10)
        try reveal(app.staticTexts["收藏"], in: app, needsHitTarget: false)
        XCTAssertTrue(app.staticTexts["收藏"].exists)
        try reveal(app.staticTexts["固定"], in: app, needsHitTarget: false)
        XCTAssertTrue(app.staticTexts["固定"].exists)
        let collectionsScreenshot = XCTAttachment(screenshot: app.screenshot())
        collectionsScreenshot.name = "Favorites and pinned groups after relaunch"
        collectionsScreenshot.lifetime = .keepAlways
        add(collectionsScreenshot)
        try reveal(app.buttons["group-row-Choice"], in: app)
        app.buttons["group-row-Choice"].tap()
        let restoredNode = app.descendants(matching: .any)["current-node"].firstMatch
        try reveal(restoredNode, in: app, upward: false, needsHitTarget: false)
        expectation(for: acknowledged, evaluatedWith: restoredNode)
        waitForExpectations(timeout: 10)
        try reveal(app.staticTexts["合成配置测试，不建立系统隧道。"], in: app, upward: false, needsHitTarget: false)
        XCTAssertTrue(app.staticTexts["合成配置测试，不建立系统隧道。"].exists)
        try reveal(app.buttons["取消收藏 B"], in: app)
        XCTAssertTrue(app.buttons["取消收藏 B"].exists)
        app.buttons["node-display-options"].tap()
        app.buttons["仅看收藏"].tap()
        try reveal(app.buttons["选择 B"], in: app)
        XCTAssertTrue(app.buttons["选择 B"].exists)
        let noOther = NSPredicate(format: "exists == false")
        expectation(for: noOther, evaluatedWith: app.buttons["选择 A"])
        waitForExpectations(timeout: 10)
        let restoredScreenshot = XCTAttachment(screenshot: app.screenshot())
        restoredScreenshot.name = "Favorites and pinned group persisted with restored B"
        restoredScreenshot.lifetime = .keepAlways
        add(restoredScreenshot)
    }
}


// 大字号下 List 会按可见范围创建单元格；先滚动到真实控件再执行断言或点击。
@MainActor private extension ConfigurationJourneyTests {
    func reveal(_ element: XCUIElement, in app: XCUIApplication,
                upward: Bool = true, needsHitTarget: Bool = true) throws {
        for _ in 0..<10 {
            if element.exists && (!needsHitTarget || element.isHittable) { return }
            if upward { app.swipeUp() } else { app.swipeDown() }
        }
        if element.exists && (!needsHitTarget || element.isHittable) { return }
        let tree = XCTAttachment(string: "Application state: \(app.state.rawValue)\n" + app.debugDescription)
        tree.name = "Unresolved scroll target " + element.identifier; tree.lifetime = .keepAlways; add(tree)
        let screen = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        screen.name = "Unresolved scroll screen"; screen.lifetime = .keepAlways; add(screen)
        XCTFail("滚动后仍未找到目标控件。")
        throw NSError(domain: "VeluneUITests", code: 1)
    }
}

extension ConfigurationJourneyTests {
    @MainActor func testOfflineCatalogAndFavoriteSurviveRelaunchWithoutConnecting() throws {
        let app = XCUIApplication()
        app.launchEnvironment["VELUNE_UI_TEST_ROOT"] = UUID().uuidString
        app.launchEnvironment["VELUNE_UI_TEST_OFFLINE"] = "1"
        app.launch()
        XCTAssertTrue(app.tabBars.buttons["代理"].waitForExistence(timeout: 15))
        app.tabBars.buttons["代理"].tap()
        try reveal(app.buttons["prepare-offline-catalog"], in: app)
        app.buttons["prepare-offline-catalog"].tap()
        let group = app.buttons["offline-group-Choice"]
        try reveal(group, in: app)
        XCTAssertTrue(group.exists)
        group.tap()
        XCTAssertTrue(app.buttons["关闭"].waitForExistence(timeout: 8))
        let favorite = app.buttons["收藏 B"]
        try reveal(favorite, in: app)
        favorite.tap()
        XCTAssertTrue(app.buttons["取消收藏 B"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["选择 B"].exists)
        let preselect = app.buttons["预选 B"]
        try reveal(preselect, in: app)
        expectation(for: NSPredicate(format: "enabled == true"), evaluatedWith: preselect)
        waitForExpectations(timeout: 10)
        preselect.tap()
        // 对齐 Clash Mi：离线预选弹窗选中后自动收起，重新打开核对下次连接节点。
        XCTAssertTrue(app.buttons["offline-group-Choice"].waitForExistence(timeout: 8))
        let queuedRowPredicate = NSPredicate(format: "label CONTAINS %@", "B")
        expectation(for: queuedRowPredicate, evaluatedWith: app.buttons["offline-group-Choice"])
        waitForExpectations(timeout: 10)
        app.buttons["offline-group-Choice"].tap()
        XCTAssertTrue(app.buttons["关闭"].waitForExistence(timeout: 8))
        let queued = app.descendants(matching: .any)["queued-node"].firstMatch
        try reveal(queued, in: app, upward: false, needsHitTarget: false)
        expectation(for: NSPredicate(format: "value == %@", "B"), evaluatedWith: queued)
        waitForExpectations(timeout: 10)
        let prepared = XCTAttachment(screenshot: app.screenshot())
        prepared.name = "Offline favorite and next-connection choice B"
        prepared.lifetime = .keepAlways
        add(prepared)
        app.terminate()
        app.launch()
        XCTAssertTrue(app.tabBars.buttons["代理"].waitForExistence(timeout: 15))
        app.tabBars.buttons["代理"].tap()
        try reveal(app.buttons["offline-group-Choice"], in: app)
        app.buttons["offline-group-Choice"].tap()
        XCTAssertTrue(app.buttons["关闭"].waitForExistence(timeout: 8))
        try reveal(app.buttons["取消收藏 B"], in: app)
        XCTAssertTrue(app.buttons["取消收藏 B"].exists)
        XCTAssertFalse(app.buttons["选择 B"].exists)
        let restoredQueue = app.descendants(matching: .any)["queued-node"].firstMatch
        try reveal(restoredQueue, in: app, upward: false, needsHitTarget: false)
        expectation(for: NSPredicate(format: "value == %@", "B"), evaluatedWith: restoredQueue)
        waitForExpectations(timeout: 10)
        // 底部弹窗开启时遮挡标签栏，先关闭弹窗再切换至「概览」。
        app.buttons["关闭"].tap()
        app.tabBars.buttons["概览"].tap()
        let mode = app.segmentedControls["preselect-mode"]
        XCTAssertTrue(mode.waitForExistence(timeout: 10))
        mode.buttons["直连"].tap()
        XCTAssertTrue(app.staticTexts["直连模式下流量不经过代理节点。"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["overview-offline-group"].exists)
        dashboardCapture(app, "Velune-offline-direct")
        mode.buttons["全局"].tap()
        XCTAssertTrue(app.buttons["overview-offline-group"].waitForExistence(timeout: 8))
        XCTAssertTrue(mode.buttons["全局"].isSelected)
        dashboardCapture(app, "Velune-offline-mode")
        app.terminate()
        app.launchEnvironment["VELUNE_UI_TEST_NODES"] = "1"
        app.launchEnvironment["VELUNE_UI_TEST_APPLY_PRESELECTION"] = "1"
        app.launch()
        let confirmed = app.segmentedControls["overview-mode"]
        XCTAssertTrue(confirmed.waitForExistence(timeout: 15))
        XCTAssertTrue(confirmed.buttons["全局"].isSelected)
        XCTAssertTrue(app.tabBars.buttons["代理"].waitForExistence(timeout: 15))
        app.tabBars.buttons["代理"].tap()
        try reveal(app.staticTexts["本次启动已应用 1 个离线预选。"], in: app, needsHitTarget: false)
        try reveal(app.buttons["group-row-Choice"], in: app)
        app.buttons["group-row-Choice"].tap()
        let active = app.descendants(matching: .any)["current-node"].firstMatch
        try reveal(active, in: app, upward: false, needsHitTarget: false)
        expectation(for: NSPredicate(format: "value == %@", "B"), evaluatedWith: active)
        waitForExpectations(timeout: 10)
        XCTAssertTrue(app.staticTexts["合成配置测试，不建立系统隧道。"].exists)
        let applied = XCTAttachment(screenshot: app.screenshot())
        applied.name = "Queued B acknowledged by synthetic core startup"
        applied.lifetime = .keepAlways
        add(applied)
    }
}

extension ConfigurationJourneyTests {
    @MainActor func testSyncSelectionManualCheckAndRelaunch() throws { try syncJourney(darkLarge: false) }
    @MainActor func testSyncSelectionDarkLargeType() throws { try syncJourney(darkLarge: true) }
    @MainActor private func syncJourney(darkLarge: Bool) throws {
        let app = XCUIApplication()
        app.launchEnvironment["VELUNE_UI_TEST_ROOT"] = UUID().uuidString
        app.launchEnvironment["VELUNE_UI_TEST_SYNC"] = "1"
        app.launchEnvironment["VELUNE_UI_TEST_OFFLINE"] = "1"
        app.launchArguments = ["-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN", "-AppleInterfaceStyle", darkLarge ? "Dark" : "Light"]
        if darkLarge {
            app.launchEnvironment["VELUNE_UI_TEST_DARK"] = "1"
            app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
        }
        app.launch()
        try openSyncSettings(app)
        XCTAssertTrue(app.buttons["sync-setup"].waitForExistence(timeout: 10))
        app.buttons["sync-setup"].tap()
        let enrollment = app.buttons["sync-enroll"]
        XCTAssertTrue(enrollment.waitForExistence(timeout: 10)); enrollment.tap()
        let toggle = app.switches.matching(NSPredicate(format: "identifier BEGINSWITH %@", "sync-profile-")).firstMatch
        XCTAssertTrue(toggle.waitForExistence(timeout: 10))
        toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)).tap()
        XCTAssertEqual(toggle.value as? String, "1")
        app.buttons["sync-enroll-confirm"].tap()
        let sync = app.buttons["sync-now"]
        XCTAssertTrue(sync.waitForExistence(timeout: 15))
        let manage = app.buttons["sync-enroll"]
        try reveal(manage, in: app); manage.tap()
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@ AND label CONTAINS %@", "Node UI fixture", "已加入")).firstMatch.waitForExistence(timeout: 10))
        app.buttons["取消"].tap()
        try reveal(sync, in: app, upward: false); sync.tap()
        let checked = app.staticTexts["sync-checked"]
        try reveal(checked, in: app, needsHitTarget: false)
        XCTAssertTrue(checked.exists)
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = darkLarge ? "Sync checked dark large type" : "Sync checked light"
        attachment.lifetime = .keepAlways; add(attachment)
        app.terminate(); app.launch()
        try openSyncSettings(app)
        XCTAssertTrue(app.buttons["sync-now"].waitForExistence(timeout: 15))
        try reveal(app.buttons["sync-stop"], in: app)
        app.buttons["sync-stop"].tap()
        let confirm = app.buttons.matching(NSPredicate(format: "label == %@ AND identifier != %@", "停止同步", "sync-stop")).firstMatch
        XCTAssertTrue(confirm.waitForExistence(timeout: 5)); confirm.tap()
        XCTAssertTrue(app.buttons["sync-setup"].waitForExistence(timeout: 10))
        app.terminate(); app.launch()
        try openSyncSettings(app)
        XCTAssertTrue(app.buttons["sync-setup"].waitForExistence(timeout: 10))
        app.buttons["sync-setup"].tap()
        XCTAssertTrue(app.buttons["sync-enroll"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["sync-now"].exists)
    }
    @MainActor func testUnconfiguredBuildDoesNotOfferCloudWrites() throws {
        let app = XCUIApplication()
        app.launchEnvironment["VELUNE_UI_TEST_ROOT"] = UUID().uuidString
        app.launch()
        try openSyncSettings(app)
        XCTAssertTrue(app.staticTexts["此版本尚未开通 iCloud 能力，配置仍保存在本机。"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["sync-setup"].exists)
        XCTAssertFalse(app.buttons["sync-enroll"].exists)
    }
    @MainActor private func openSyncSettings(_ app: XCUIApplication) throws {
        let tab = app.tabBars.buttons["设置"]
        XCTAssertTrue(tab.waitForExistence(timeout: 15)); tab.tap()
        let link = app.buttons["sync-settings-link"]
        XCTAssertTrue(link.waitForExistence(timeout: 10)); link.tap()
    }
}

extension ConfigurationJourneyTests {
    @MainActor func testRemoteCollectionsRefreshAndRunningSnapshotNotice() throws {
        let app = feedbackApp()
        app.launch()
        try openFeedbackNodes(app)
        let favorites = app.buttons["feedback-favorites"]
        expectation(for: NSPredicate(format: "enabled == true"), evaluatedWith: favorites)
        waitForExpectations(timeout: 10); favorites.tap()
        try reveal(app.staticTexts["B"].firstMatch, in: app, needsHitTarget: false)
        XCTAssertTrue(app.staticTexts["B"].firstMatch.exists)
        XCTAssertTrue(app.staticTexts["Choice"].firstMatch.exists)
        let update = app.buttons["feedback-yaml"]
        try reveal(update, in: app, upward: false); update.tap()
        app.tabBars.buttons["概览"].tap()
        let updated = app.descendants(matching: .any)["running-profile-updated"].firstMatch
        try reveal(updated, in: app, needsHitTarget: false)
        XCTAssertTrue(updated.exists)
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = "Running snapshot retained after library update"
        attachment.lifetime = .keepAlways; add(attachment)
        app.tabBars.buttons["代理"].tap()
        let deletion = app.buttons["feedback-delete"]
        try reveal(deletion, in: app, upward: false); deletion.tap()
        app.tabBars.buttons["概览"].tap()
        let removed = app.descendants(matching: .any)["running-profile-removed"].firstMatch
        try reveal(removed, in: app, needsHitTarget: false)
        XCTAssertTrue(removed.exists)
        XCTAssertTrue(app.staticTexts["本机资料联动测试，不访问 iCloud 或建立隧道。"].exists)
    }
    @MainActor func testConflictRecoveryRetentionAndPersistence() throws { try recoveryJourney(darkLarge: false) }
    @MainActor func testConflictRecoveryDarkLargeType() throws { try recoveryJourney(darkLarge: true) }
    @MainActor private func recoveryJourney(darkLarge: Bool) throws {
        let app = feedbackApp()
        if darkLarge {
            app.launchEnvironment["VELUNE_UI_TEST_DARK"] = "1"
            app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
        }
        app.launch(); try openFeedbackNodes(app)
        let conflict = app.buttons["feedback-conflict"]
        try reveal(conflict, in: app)
        expectation(for: NSPredicate(format: "enabled == true"), evaluatedWith: conflict)
        waitForExpectations(timeout: 10); conflict.tap()
        app.tabBars.buttons["配置"].tap()
        let recoveries = app.buttons["open-conflict-recoveries"]
        XCTAssertTrue(recoveries.waitForExistence(timeout: 15)); recoveries.tap()
        let row = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "conflict-row-")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 10)); row.tap()
        let retain = app.buttons["retain-conflict-recovery"]
        try reveal(retain, in: app)
        XCTAssertTrue(retain.isEnabled); retain.tap()
        let retained = app.staticTexts.matching(NSPredicate(format: "identifier == %@ AND label CONTAINS %@", "recovery-state", "已保留")).firstMatch
        try reveal(retained, in: app, upward: false, needsHitTarget: false)
        XCTAssertTrue(retained.exists)
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = darkLarge ? "Conflict recovery retained dark large type" : "Conflict recovery retained light"
        attachment.lifetime = .keepAlways; add(attachment)
        let select = app.buttons["select-conflict-recovery"]
        try reveal(select, in: app); select.tap()
        XCTAssertTrue(app.buttons["已设为下次连接配置"].waitForExistence(timeout: 10))
        app.terminate()
        app.launchEnvironment.removeValue(forKey: "VELUNE_UI_TEST_OFFLINE")
        app.launch()
        XCTAssertTrue(app.tabBars.buttons["配置"].waitForExistence(timeout: 15)); app.tabBars.buttons["配置"].tap()
        XCTAssertTrue(app.buttons["open-conflict-recoveries"].waitForExistence(timeout: 10))
        app.buttons["open-conflict-recoveries"].tap()
        XCTAssertTrue(app.staticTexts["已保留为独立配置"].firstMatch.waitForExistence(timeout: 10))
    }
    @MainActor private func feedbackApp() -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["VELUNE_UI_TEST_ROOT"] = UUID().uuidString
        app.launchEnvironment["VELUNE_UI_TEST_OFFLINE"] = "1"
        app.launchEnvironment["VELUNE_UI_TEST_LIBRARY_FEEDBACK"] = "1"
        app.launchArguments = ["-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        return app
    }
    @MainActor private func openFeedbackNodes(_ app: XCUIApplication) throws {
        let tab = app.tabBars.buttons["代理"]
        XCTAssertTrue(tab.waitForExistence(timeout: 15)); tab.tap()
        XCTAssertTrue(app.buttons["feedback-favorites"].waitForExistence(timeout: 10))
    }
}

extension ConfigurationJourneyTests {
    @MainActor func testUploadCollisionRecoveryAndRelaunch() throws { try uploadCollisionJourney(darkLarge: false) }
    @MainActor func testUploadCollisionRecoveryDarkLargeType() throws { try uploadCollisionJourney(darkLarge: true) }
    @MainActor private func uploadCollisionJourney(darkLarge: Bool) throws {
        let app = XCUIApplication()
        app.launchEnvironment["VELUNE_UI_TEST_ROOT"] = UUID().uuidString
        app.launchEnvironment["VELUNE_UI_TEST_SYNC"] = "1"
        app.launchEnvironment["VELUNE_UI_TEST_OFFLINE"] = "1"
        app.launchEnvironment["VELUNE_UI_TEST_UPLOAD_COLLISION"] = "1"
        app.launchArguments = ["-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        if darkLarge {
            app.launchEnvironment["VELUNE_UI_TEST_DARK"] = "1"
            app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
        }
        app.launch(); try openSyncSettings(app)
        XCTAssertTrue(app.buttons["sync-setup"].waitForExistence(timeout: 10)); app.buttons["sync-setup"].tap()
        XCTAssertTrue(app.buttons["sync-enroll"].waitForExistence(timeout: 10)); app.buttons["sync-enroll"].tap()
        let toggle = app.switches.matching(NSPredicate(format: "identifier BEGINSWITH %@", "sync-profile-")).firstMatch
        XCTAssertTrue(toggle.waitForExistence(timeout: 10)); toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)).tap()
        app.buttons["sync-enroll-confirm"].tap()
        XCTAssertTrue(app.buttons["sync-now"].waitForExistence(timeout: 15)); app.buttons["sync-now"].tap()
        let collision = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "sync-upload-collision-")).firstMatch
        try reveal(collision, in: app); XCTAssertTrue(collision.waitForExistence(timeout: 10)); collision.tap()
        let recover = app.buttons["recover-upload-collision"]
        try reveal(recover, in: app); XCTAssertTrue(recover.waitForExistence(timeout: 10))
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = darkLarge ? "Upload collision preview dark large type" : "Upload collision preview light"
        attachment.lifetime = .keepAlways; add(attachment)
        recover.tap()
        let confirm = app.buttons.matching(identifier: "confirm-upload-collision").firstMatch
        XCTAssertTrue(confirm.waitForExistence(timeout: 5)); confirm.tap()
        let completed = app.descendants(matching: .any)["upload-collision-completed"].firstMatch
        try reveal(completed, in: app, upward: false, needsHitTarget: false)
        XCTAssertTrue(completed.waitForExistence(timeout: 15))
        let saved = XCTAttachment(screenshot: app.screenshot())
        saved.name = darkLarge ? "Upload collision recovered dark large type" : "Upload collision recovered light"
        saved.lifetime = .keepAlways; add(saved)
        app.terminate(); app.launch()
        try openSyncSettings(app)
        XCTAssertTrue(app.buttons["sync-now"].waitForExistence(timeout: 15)); app.buttons["sync-now"].tap()
        let checked = app.staticTexts["sync-checked"]
        try reveal(checked, in: app, needsHitTarget: false)
        XCTAssertTrue(checked.waitForExistence(timeout: 15))
        XCTAssertFalse(app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "sync-upload-collision-")).firstMatch.exists)
        app.tabBars.buttons["配置"].tap()
        XCTAssertTrue(app.buttons["open-conflict-recoveries"].waitForExistence(timeout: 10))
    }
}

extension ConfigurationJourneyTests {
    @MainActor private func dashboardCapture(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    @MainActor func testDashboardRoutesAndMode() throws {
        let app = XCUIApplication()
        app.launchEnvironment["VELUNE_UI_TEST_ROOT"] = UUID().uuidString
        app.launchEnvironment["VELUNE_UI_TEST_NODES"] = "1"
        app.launch()
        let mode = app.segmentedControls["overview-mode"]
        XCTAssertTrue(mode.waitForExistence(timeout: 20))
        let group = app.buttons["overview-group"]
        XCTAssertTrue(group.waitForExistence(timeout: 8))
        dashboardCapture(app, "Velune-control-overview")
        mode.buttons["直连"].tap()
        XCTAssertTrue(app.staticTexts["直连模式下流量不经过代理节点。"].waitForExistence(timeout: 5))
        XCTAssertFalse(group.exists)
        mode.buttons["规则"].tap()
        XCTAssertTrue(group.waitForExistence(timeout: 5))
        group.tap()
        let select = app.buttons["选择 B"]
        XCTAssertTrue(select.waitForExistence(timeout: 8))
        select.tap()
        let current = app.descendants(matching: .any)["current-node"].firstMatch
        expectation(for: NSPredicate(format: "value == %@", "B"), evaluatedWith: current)
        waitForExpectations(timeout: 10)
        app.navigationBars.buttons.element(boundBy: 0).tap()
        XCTAssertTrue(group.waitForExistence(timeout: 8))
        XCTAssertTrue(group.label.contains("B"))
        app.buttons["all-nodes"].tap()
        XCTAssertTrue(app.buttons["delay-sort-toggle"].waitForExistence(timeout: 8))
        XCTAssertTrue(app.buttons["group-row-Choice"].waitForExistence(timeout: 8))
        dashboardCapture(app, "Velune-nodes")
    }
}
