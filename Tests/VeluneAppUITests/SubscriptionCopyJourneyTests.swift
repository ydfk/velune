import XCTest

final class SubscriptionCopyJourneyTests: XCTestCase {
    @MainActor func testIndependentCopyEditSubscriptionUpdateAndReopen() throws { try journey(darkLarge: false) }
    @MainActor func testDarkMaximumTypeIndependentCopyAndReopen() throws { try journey(darkLarge: true) }

    @MainActor private func journey(darkLarge: Bool) throws {
        let app = XCUIApplication()
        app.launchEnvironment["VELUNE_UI_TEST_ROOT"] = UUID().uuidString
        app.launchEnvironment["VELUNE_UI_TEST_REVISION"] = "1"
        app.launchEnvironment["VELUNE_UI_TEST_REVISION_REMOTE"] = "1"
        app.launchArguments = ["-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        if darkLarge {
            app.launchEnvironment["VELUNE_UI_TEST_DARK"] = "1"
            app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
        }
        app.launch()
        let remote = "资源订阅测试配置", copy = remote + " 副本"
        try list(app); try open(remote, app)
        let source = app.staticTexts["revision-source"]; try reveal(source, app, needsHit: false)
        let original = source.label
        XCTAssertTrue(original.contains("proxy-providers:"))
        let manage = app.buttons["管理与分享"]; try reveal(manage, app); manage.tap()
        let duplicate = app.buttons["复制为本地配置"]; try reveal(duplicate, app); duplicate.tap()
        try reveal(app.descendants(matching: .any)["profile-selected"], app, needsHit: false)
        try back(app); try open(copy, app)
        let editor = app.textViews["revision-yaml"]; try reveal(editor, app)
        XCTAssertEqual(editor.value as? String, original)
        let edited = original + "\n# independent local copy\n"
        editor.tap()
        let select = app.buttons["revision-select-all"]; XCTAssertTrue(select.waitForExistence(timeout: 5)); select.tap()
        editor.typeText(edited); XCTAssertEqual(editor.value as? String, edited)
        let done = app.buttons["revision-keyboard-done"]; XCTAssertEqual(app.buttons.matching(identifier: "revision-keyboard-done").count, 1)
        XCTAssertTrue(done.isHittable); done.tap()
        expectation(for: NSPredicate(format: "exists == false"), evaluatedWith: app.keyboards.firstMatch); waitForExpectations(timeout: 5)
        try deferResources(app)
        let save = app.buttons["revision-submit"]; try reveal(save, app); save.tap()
        try notice(app, contains: "原文已保存")
        capture(app, darkLarge ? "Independent copy saved dark maximum type" : "Independent copy saved")
        let selectCopy = app.buttons["设为当前配置"]; try reveal(selectCopy, app); XCTAssertTrue(selectCopy.isEnabled)
        try back(app); try open(remote, app)
        try reveal(source, app, needsHit: false); XCTAssertEqual(source.label, original)
        XCTAssertFalse(app.textViews["revision-yaml"].exists)
        try deferResources(app); let update = app.buttons["revision-submit"]; try reveal(update, app); update.tap()
        try notice(app, contains: "原文已保存")
        try reveal(source, app, needsHit: false)
        XCTAssertTrue(source.label.contains("synthetic subscription revision"))
        XCTAssertFalse(source.label.contains("independent local copy"))
        capture(app, darkLarge ? "Original subscription updates independently dark maximum type" : "Original subscription updates independently")
        app.terminate(); app.launch(); try list(app); try open(copy, app)
        try reveal(app.textViews["revision-yaml"], app, needsHit: false)
        XCTAssertEqual(app.textViews["revision-yaml"].value as? String, edited)
        capture(app, darkLarge ? "Independent copy reopened dark maximum type" : "Independent copy reopened")
        try back(app); try open(remote, app); try reveal(source, app, needsHit: false)
        XCTAssertTrue(source.label.contains("synthetic subscription revision"))
        XCTAssertFalse(source.label.contains("independent local copy"))
    }
    @MainActor private func list(_ app: XCUIApplication) throws {
        XCTAssertTrue(app.tabBars.buttons["配置"].waitForExistence(timeout: 20)); app.tabBars.buttons["配置"].tap()
    }
    @MainActor private func open(_ name: String, _ app: XCUIApplication) throws {
        let row = app.staticTexts[name]; XCTAssertTrue(row.waitForExistence(timeout: 15)); row.tap()
        let openSource = app.buttons["revision-open"]
        try reveal(openSource, app)
        XCTAssertFalse(app.textViews["revision-yaml"].exists)
        XCTAssertFalse(app.staticTexts["revision-source"].exists)
        openSource.tap()
        let options = app.buttons["高级选项"]
        try reveal(options, app)
        options.tap()
        try reveal(app.buttons["revision-reload"], app)
    }
    @MainActor private func back(_ app: XCUIApplication) throws {
        let back = app.navigationBars.buttons.element(boundBy: 0)
        XCTAssertTrue(back.isHittable); back.tap()
    }
    @MainActor private func deferResources(_ app: XCUIApplication) throws {
        let toggle = app.switches["revision-defer-resources"]; try reveal(toggle, app)
        XCTAssertEqual(toggle.value as? String, "0")
        let thumb = toggle.switches.firstMatch
        if thumb.exists { thumb.tap() } else { toggle.tap() }
        expectation(for: NSPredicate(format: "value == %@", "1"), evaluatedWith: toggle); waitForExpectations(timeout: 5)
    }
    @MainActor private func notice(_ app: XCUIApplication, contains text: String) throws {
        let value = app.staticTexts["revision-notice"]; try reveal(value, app, needsHit: false)
        expectation(for: NSPredicate(format: "label CONTAINS %@", text), evaluatedWith: value); waitForExpectations(timeout: 15)
    }
    @MainActor private func reveal(_ value: XCUIElement, _ app: XCUIApplication, needsHit: Bool = true) throws {
        for up in [true, false] {
            for _ in 0..<14 {
                let top = app.navigationBars.firstMatch.frame.maxY + 8
                let bottom = min(app.tabBars.firstMatch.frame.minY - 8, app.frame.maxY - 50)
                if value.exists, value.frame.minY >= top, value.frame.maxY <= bottom, (!needsHit || value.isHittable) { return }
                if value.exists, !needsHit, value.frame.intersects(CGRect(x: 0, y: top, width: app.frame.width, height: bottom - top)) { return }
                let movingUp = value.exists ? value.frame.midY > (top + bottom) / 2 : up
                let start = app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: app.frame.width * 0.95, dy: movingUp ? bottom - 50 : top + 50))
                let end = app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: app.frame.width * 0.95, dy: movingUp ? top + 50 : bottom - 50))
                start.press(forDuration: 0.05, thenDragTo: end)
            }
        }
        XCTFail("未能在安全范围找到控件：\(value.identifier)")
        throw JourneyFailure.unreachable
    }
    private enum JourneyFailure: Error { case unreachable }
    @MainActor private func capture(_ app: XCUIApplication, _ name: String) {
        let value = XCTAttachment(screenshot: app.screenshot()); value.name = name; value.lifetime = .keepAlways; add(value)
    }
}
