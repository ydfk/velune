import XCTest

final class ResourceJourneyTests: XCTestCase {
    @MainActor func testResourcePrepareAndReopenUsesRealPublishedCache() throws {
        let app = application(prepared: false); app.launch(); try open(app)
        let notPrepared = app.staticTexts["resource-not-prepared"]; try reveal(notPrepared, app: app); capture(app, "Resources not prepared light")
        try update(app)
        let updated = app.staticTexts["resource-updated"]; try reveal(updated, app: app); XCTAssertTrue(updated.exists); capture(app, "Resources prepared light")
        let digest = try inspectNode(app, count: "2", captureName: "Prepared resource file light")
        app.terminate(); app.launch(); try open(app)
        XCTAssertTrue(app.descendants(matching: .any)["resource-prepared-at"].firstMatch.waitForExistence(timeout: 10))
        let reopened = try inspectNode(app, count: "2", captureName: "Prepared resource reopened")
        XCTAssertEqual(digest, reopened)
    }
    @MainActor func testResourceFailureRetainsVerifiedCache() throws {
        let app = application(prepared: true); app.launchEnvironment["VELUNE_UI_TEST_RESOURCE_FAILURE"] = "1"
        app.launch(); try open(app); let old = try inspectNode(app, count: "1", captureName: "Original prepared resource")
        app.navigationBars.buttons.element(boundBy: 0).tap(); try update(app)
        let error = app.staticTexts["resource-error"]; try reveal(error, app: app); XCTAssertTrue(error.label.contains("下载未完成"))
        XCTAssertFalse(app.staticTexts["resource-updated"].exists); capture(app, "Resource failure retains last read")
        XCTAssertEqual(old, try inspectNode(app, count: "1", captureName: "Resource retained after failed update"))
    }
    @MainActor func testResourceDarkMaximumTypeUpdateAndDetails() throws {
        let app = application(prepared: true); app.launchEnvironment["VELUNE_UI_TEST_DARK"] = "1"
        app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
        app.launch(); try open(app); capture(app, "Resources first viewport dark large")
        let prepared = app.descendants(matching: .any)["resource-prepared-at"].firstMatch; try reveal(prepared, app: app); capture(app, "Resources controls dark large")
        try update(app); let updated = app.staticTexts["resource-updated"]; try reveal(updated, app: app); capture(app, "Resource update feedback dark large")
        _ = try inspectNode(app, count: "2", captureName: "Resource detail dark large")
    }
    @MainActor func testResourceCancellationPreservesPreparedCache() throws {
        let app = application(prepared: true); app.launchEnvironment["VELUNE_UI_TEST_RESOURCE_DELAY"] = "1"
        app.launch(); try open(app); try update(app)
        let cancel = app.buttons["resource-cancel"]; try reveal(cancel, app: app); cancel.tap()
        let failure = app.staticTexts["resource-error"]; try reveal(failure, app: app)
        XCTAssertTrue(failure.label.contains("取消")); capture(app, "Resource preparation cancelled")
        let reload = app.buttons["resource-reload"]; try revealUp(reload, app: app); reload.tap()
        _ = try inspectNode(app, count: "1", captureName: "Resource cache after cancellation")
    }
    @MainActor func testFailedInitialResourcePreparationDoesNotInventCache() throws {
        let app = application(prepared: false); app.launchEnvironment["VELUNE_UI_TEST_RESOURCE_FAILURE"] = "1"
        app.launch(); try open(app); try update(app)
        let failure = app.staticTexts["resource-error"]; try reveal(failure, app: app)
        XCTAssertTrue(failure.exists); XCTAssertFalse(app.descendants(matching: .any)["resource-prepared-at"].firstMatch.exists)
        XCTAssertFalse(app.staticTexts["resource-updated"].exists); capture(app, "Resource initial preparation failure")
    }
    @MainActor func testConfigurationWithoutProviderShowsExplicitEmptyInventory() throws {
        let app = application(prepared: false); app.launchEnvironment["VELUNE_UI_TEST_RESOURCE_EMPTY"] = "1"
        app.launch(); try open(app)
        let empty = app.staticTexts["未声明节点或规则资源"]; try reveal(empty, app: app); XCTAssertTrue(empty.exists); app.swipeUp(); capture(app, "Resources empty inventory")
    }
    @MainActor private func application(prepared: Bool) -> XCUIApplication {
        let app = XCUIApplication(); app.launchEnvironment["VELUNE_UI_TEST_ROOT"] = UUID().uuidString
        app.launchEnvironment["VELUNE_UI_TEST_RESOURCES"] = "1"
        if prepared { app.launchEnvironment["VELUNE_UI_TEST_RESOURCE_PREPARED"] = "1" }
        app.launchArguments = ["-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        return app
    }
    @MainActor private func open(_ app: XCUIApplication) throws {
        XCTAssertTrue(app.tabBars.buttons["配置"].waitForExistence(timeout: 15)); app.tabBars.buttons["配置"].tap()
        let profile = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@ AND label CONTAINS %@", "profile-row-", "资源准备测试配置")).firstMatch
        try reveal(profile, app: app); profile.tap()
        let resources = app.buttons["profile-resources-link"]; try reveal(resources, app: app); resources.tap()
    }
    @MainActor private func update(_ app: XCUIApplication) throws {
        let introduction = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "更新会按这份配置的来源")).firstMatch
        for _ in 0..<20 { if introduction.exists && introduction.isHittable { break }; app.swipeDown() }
        let update = app.buttons["resource-update"]; try reveal(update, app: app); XCTAssertTrue(update.isEnabled)
        if app.launchEnvironment["VELUNE_UI_TEST_DARK"] == "1" { capture(app, "Resources actions dark large") }
        update.tap()
    }
    @MainActor private func inspectNode(_ app: XCUIApplication, count: String, captureName: String) throws -> String {
        let node = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@ AND label CONTAINS %@", "profile-resource-", "nodes")).firstMatch
        try reveal(node, app: app); node.tap()
        let frozen = app.descendants(matching: .any)["resource-frozen-count"].firstMatch; try reveal(frozen, app: app)
        XCTAssertTrue(frozen.label.hasSuffix(count), frozen.debugDescription); capture(app, captureName + " count")
        let digest = app.staticTexts["resource-file-digest"]; try reveal(digest, app: app)
        XCTAssertEqual(digest.label.count, 64)
        // 系统将栏后文字也判为可点击；证据截图还需把完整校验值滚出底部栏。
        for _ in 0..<4 {
            if digest.frame.maxY < app.tabBars.firstMatch.frame.minY - 8 { break }
            app.swipeUp()
        }
        XCTAssertLessThan(digest.frame.maxY, app.tabBars.firstMatch.frame.minY)
        capture(app, captureName + " checksum")
        return digest.label
    }
    @MainActor private func reveal(_ element: XCUIElement, app: XCUIApplication) throws { try scroll(element, app: app, up: true) }
    @MainActor private func revealUp(_ element: XCUIElement, app: XCUIApplication) throws { try scroll(element, app: app, up: false) }
    @MainActor private func scroll(_ element: XCUIElement, app: XCUIApplication, up: Bool) throws {
        for _ in 0..<40 { if element.exists && element.isHittable { return }; if up { app.swipeUp() } else { app.swipeDown() } }
        if element.exists && element.isHittable { return }
        let tree = XCTAttachment(string: app.debugDescription); tree.name = "Resource control missing"; tree.lifetime = .keepAlways; add(tree)
        XCTFail("资源控件未出现"); throw NSError(domain: "VeluneResourceUITests", code: 1)
    }
    @MainActor private func capture(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot()); shot.name = name; shot.lifetime = .keepAlways; add(shot)
    }
}
