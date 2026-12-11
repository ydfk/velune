import XCTest

final class RuleJourneyTests: XCTestCase {
    @MainActor func testActualCoreMainMatchAndEmptyFullCondition() throws {
        let app = application(core: true, rich: false); app.launch(); try open(app)
        let main = app.buttons["rule-scope-0"]; try reveal(main, app: app); capture(app, "Actual main scope light"); main.tap()
        let item = app.buttons["rule-entry-0"]; try reveal(item, app: app)
        XCTAssertTrue(item.label.contains("全部流量")); capture(app, "Actual main match light"); item.tap()
        let full = app.buttons["rule-full-payload"]; try reveal(full, app: app); full.tap()
        let empty = app.staticTexts["rule-text-content"]; try reveal(empty, app: app)
        XCTAssertEqual(empty.label, "此字段为空"); XCTAssertFalse(app.buttons["rule-text-next"].isEnabled)
        capture(app, "Actual empty match field")
    }
    @MainActor func testActualRichRulesSearchPagesSubRulesAndFullField() throws { try richJourney(darkLarge: false) }
    @MainActor func testActualRichRulesDarkMaximumType() throws { try richJourney(darkLarge: true) }
    @MainActor func testActualFullScopeNameAndTargetFields() throws {
        let app = application(core: true, rich: true); app.launch(); try open(app)
        let sub = app.buttons["rule-scope-2"]; try reveal(sub, app: app); sub.tap()
        let name = app.buttons["完整列表名称"]; try reveal(name, app: app); name.tap()
        let content = app.staticTexts["rule-text-content"]; try reveal(content, app: app)
        XCTAssertEqual(content.label, "媒体与工作"); capture(app, "Actual full subrule name")
        app.navigationBars.buttons.element(boundBy: 0).tap()
        let rule = app.buttons["rule-entry-0"]; try reveal(rule, app: app); rule.tap()
        let target = app.buttons["rule-full-target"]; try reveal(target, app: app); target.tap()
        try reveal(content, app: app); XCTAssertEqual(content.label, "Choice"); capture(app, "Actual full rule target")
    }
    @MainActor func testDisconnectedRulesDoNotInventLoadedLists() throws {
        let app = application(core: false, rich: false); app.launch(); try open(app)
        let empty = app.staticTexts["尚未连接"]; try reveal(empty, app: app)
        XCTAssertFalse(app.buttons["rule-scope-0"].exists); capture(app, "Rules disconnected")
    }
    @MainActor func testRuleReadFailureDoesNotBecomeEmptySuccess() throws {
        let app = application(core: true, rich: true); app.launchEnvironment["VELUNE_UI_TEST_RULE_FAILURE"] = "1"
        app.launch(); try open(app)
        let error = app.staticTexts["rule-error"]; try reveal(error, app: app)
        XCTAssertTrue(error.exists); XCTAssertFalse(app.buttons["rule-scope-0"].exists); capture(app, "Rules read failure")
    }
    @MainActor private func richJourney(darkLarge: Bool) throws {
        let app = application(core: true, rich: true)
        let variant = darkLarge ? "dark large" : "light"
        if darkLarge {
            app.launchEnvironment["VELUNE_UI_TEST_DARK"] = "1"
            app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
        }
        app.launch(); try open(app); capture(app, "Rich scopes first viewport " + variant)
        let main = app.buttons["rule-scope-0"]; try reveal(main, app: app); capture(app, "Rich scope list " + variant); main.tap()
        let first = app.buttons["rule-entry-0"]; try reveal(first, app: app); capture(app, "Rich rule order " + variant)
        let more = app.buttons["rule-more"]; try reveal(more, app: app); more.tap()
        let next = app.buttons["rule-entry-16"]; try reveal(next, app: app); capture(app, "Rich rule page " + variant)
        try search("not-a-rule", app: app)
        let empty = app.staticTexts["没有匹配的规则"]; try reveal(empty, app: app); XCTAssertTrue(empty.exists)
        capture(app, "Rich rule search empty " + variant)
        try search("DomainRegex", app: app)
        let regex = app.buttons["rule-entry-40"]; try reveal(regex, app: app); regex.tap()
        guard app.navigationBars["规则详情"].waitForExistence(timeout: 5) else { XCTFail("未进入规则详情"); throw NSError(domain: "VeluneRuleUITests", code: 2) }; capture(app, "Long rule detail " + variant)
        let payload = app.buttons["rule-full-payload"]; try reveal(payload, app: app); payload.tap()
        let content = app.staticTexts["rule-text-content"]; try reveal(content, app: app)
        XCTAssertTrue(content.label.hasPrefix("长条件")); capture(app, "Full condition first segment " + variant)
        let forward = app.buttons["rule-text-next"]; try reveal(forward, app: app); XCTAssertTrue(forward.isEnabled); forward.tap()
        XCTAssertTrue(content.waitForExistence(timeout: 5)); XCTAssertTrue(content.label.hasSuffix("终点"))
        try reveal(forward, app: app); XCTAssertFalse(forward.isEnabled); capture(app, "Full condition last segment " + variant)
        let backward = app.buttons["rule-text-back"]; XCTAssertTrue(backward.isEnabled); backward.tap()
        XCTAssertTrue(content.waitForExistence(timeout: 5)); XCTAssertFalse(content.label.hasSuffix("终点"))
        app.navigationBars.buttons.element(boundBy: 0).tap(); app.navigationBars.buttons.element(boundBy: 0).tap()
        try search("SubRules", app: app)
        let reference = app.buttons["rule-entry-42"]; try reveal(reference, app: app); reference.tap()
        let sub = app.buttons["rule-open-sub"]; try reveal(sub, app: app); sub.tap()
        let child = app.buttons["rule-entry-0"]; try reveal(child, app: app)
        XCTAssertTrue(child.label.contains("video.velune.test")); capture(app, "Actual subrule list " + variant)
    }
    @MainActor private func search(_ value: String, app: XCUIApplication) throws {
        let field = app.searchFields.firstMatch
        for _ in 0..<35 { if field.exists && field.isHittable { break }; app.swipeDown() }
        XCTAssertTrue(field.isHittable); field.tap()
        let clear = field.buttons.matching(NSPredicate(format: "label IN %@", ["Clear text", "清除文本"])).firstMatch
        if clear.exists { clear.tap() }
        field.typeText(value + "\n")
        XCTAssertEqual(field.value as? String, value)
    }
    @MainActor private func application(core: Bool, rich: Bool) -> XCUIApplication {
        let app = XCUIApplication(); app.launchEnvironment["VELUNE_UI_TEST_ROOT"] = UUID().uuidString
        if core { app.launchEnvironment["VELUNE_UI_TEST_NODES"] = "1" }
        if rich { app.launchEnvironment["VELUNE_UI_TEST_RULES"] = "1" }
        app.launchArguments = ["-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        return app
    }
    @MainActor private func open(_ app: XCUIApplication) throws {
        let link = app.buttons["runtime-rules-link"]; try reveal(link, app: app); link.tap()
    }
    @MainActor private func reveal(_ element: XCUIElement, app: XCUIApplication) throws {
        for _ in 0..<40 { if element.exists && element.isHittable { return }; app.swipeUp() }
        if element.exists && element.isHittable { return }
        let tree = XCTAttachment(string: app.debugDescription); tree.name = "Missing rule control"; tree.lifetime = .keepAlways; add(tree)
        XCTFail("规则控件未出现"); throw NSError(domain: "VeluneRuleUITests", code: 1)
    }
    @MainActor private func capture(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot()); shot.name = name; shot.lifetime = .keepAlways; add(shot)
    }
}
