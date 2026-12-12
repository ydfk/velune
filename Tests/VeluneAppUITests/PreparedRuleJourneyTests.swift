import XCTest

final class PreparedRuleJourneyTests: XCTestCase {
    @MainActor func testFrozenMembersPageSearchCompleteTextAndReturn() throws {
        let app = application(); app.launch(); try open(app)
        let range = app.descendants(matching: .any)["prepared-rules-range"].firstMatch
        XCTAssertTrue(range.waitForExistence(timeout: 15)); XCTAssertTrue(range.label.contains("1–16")); capture(app, "Frozen members light first page")
        let next = app.buttons["prepared-rules-next"]; try reveal(next, app: app); next.tap()
        expectLabel(range, contains: "17–20"); capture(app, "Frozen members light second page")
        let member = app.buttons["prepared-rule-17"]; try reveal(member, app: app); member.tap()
        let textRange = app.descendants(matching: .any)["prepared-text-range"].firstMatch
        XCTAssertTrue(textRange.waitForExistence(timeout: 10)); XCTAssertTrue(textRange.label.contains("1–1024"))
        let textNext = app.buttons["prepared-text-next"]; try reveal(textNext, app: app); textNext.tap()
        let content = app.staticTexts["prepared-text-content"]; try reveal(content, app: app)
        XCTAssertTrue(content.label.contains("velune-tail-token$")); XCTAssertFalse(textNext.isEnabled); try revealTextEnd(content, app: app); capture(app, "Frozen full text light tail viewport")
        let back = app.buttons["prepared-text-back"]; try revealUp(back, app: app); back.tap(); expectLabel(textRange, contains: "1–1024")
        app.navigationBars.buttons.element(boundBy: 0).tap(); expectLabel(range, contains: "17–20")
        try search("velune-tail-token", app: app)
        XCTAssertTrue(app.buttons["prepared-rule-17"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["prepared-rule-0"].exists)
        try search("no-such-rule", app: app)
        let empty = app.staticTexts["没有匹配的条目"]; try reveal(empty, app: app); XCTAssertTrue(empty.exists); app.swipeUp(); capture(app, "Frozen members light search empty")
    }
    @MainActor func testFrozenMembersDarkMaximumTypeFullSearchAndText() throws {
        let app = application(); app.launchEnvironment["VELUNE_UI_TEST_DARK"] = "1"
        app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
        app.launch(); try open(app, wait: false)
        capture(app, "Frozen members dark large first viewport")
        try reveal(app.descendants(matching: .any)["prepared-rules-range"].firstMatch, app: app)
        try search("velune-tail-token", app: app)
        let match = app.buttons["prepared-rule-17"]; try reveal(match, app: app); capture(app, "Frozen members dark large full search match"); match.tap()
        let next = app.buttons["prepared-text-next"]; try reveal(next, app: app); capture(app, "Frozen full text dark large controls"); next.tap()
        let content = app.staticTexts["prepared-text-content"]; try reveal(content, app: app)
        XCTAssertTrue(content.label.contains("velune-tail-token$")); try revealTextEnd(content, app: app); capture(app, "Frozen full text dark large tail viewport")
    }
    @MainActor func testReplacedPreparationClearsPreviouslyReadMembers() throws {
        let app = application(); app.launchEnvironment["VELUNE_UI_TEST_MEMBER_REPLACE"] = "1"; app.launch(); try open(app)
        let total = app.descendants(matching: .any)["prepared-rules-total"].firstMatch
        XCTAssertTrue(total.waitForExistence(timeout: 15)); XCTAssertTrue(total.label.hasSuffix("20"))
        app.buttons["prepared-rules-refresh"].tap()
        let error = app.staticTexts["prepared-rules-error"]; try reveal(error, app: app)
        expectLabel(error, contains: "准备结果已更新")
        XCTAssertFalse(total.exists); XCTAssertFalse(app.buttons["prepared-rule-0"].exists); capture(app, "Frozen members actual preparation replaced")
    }
    @MainActor func testCancelReadingDoesNotInventPageAndCanRetry() throws {
        let app = application(); app.launchEnvironment["VELUNE_UI_TEST_MEMBER_DELAY"] = "1"; app.launch(); try open(app, wait: false)
        let cancel = app.buttons["prepared-rules-cancel"]; try reveal(cancel, app: app); cancel.tap()
        let error = app.staticTexts["prepared-rules-error"]; try reveal(error, app: app); XCTAssertTrue(error.label.contains("已取消"))
        XCTAssertFalse(app.buttons["prepared-rule-0"].exists); capture(app, "Frozen members cancelled before read")
        app.buttons["prepared-rules-refresh"].tap()
        XCTAssertTrue(app.descendants(matching: .any)["prepared-rules-range"].firstMatch.waitForExistence(timeout: 10))
    }
    @MainActor func testUnpreparedResourceDoesNotOfferFrozenMemberNavigation() throws {
        let app = application(prepared: false); app.launch(); try open(app, enter: false)
        let notice = app.staticTexts["resource-members-unprepared"]; try reveal(notice, app: app)
        XCTAssertFalse(app.buttons["resource-members-link"].exists); capture(app, "Frozen members unprepared resource")
    }
    @MainActor func testInlineResourceUsesActualFrozenSingleEntry() throws {
        let app = application(); app.launch(); try open(app, name: "local")
        let entry = app.buttons["prepared-rule-0"]; try reveal(entry, app: app); XCTAssertTrue(entry.label.contains("+.static.velune.test")); entry.tap()
        let content = app.staticTexts["prepared-text-content"]; try reveal(content, app: app)
        XCTAssertEqual(content.label, "+.static.velune.test"); XCTAssertFalse(app.buttons["prepared-text-next"].isEnabled); capture(app, "Frozen inline resource full entry")
    }
    @MainActor private func application(prepared: Bool = true) -> XCUIApplication {
        let app = XCUIApplication(); app.launchEnvironment["VELUNE_UI_TEST_ROOT"] = UUID().uuidString
        app.launchEnvironment["VELUNE_UI_TEST_RESOURCES"] = "1"; app.launchEnvironment["VELUNE_UI_TEST_RESOURCE_MEMBERS"] = "1"
        if prepared { app.launchEnvironment["VELUNE_UI_TEST_RESOURCE_PREPARED"] = "1" }
        app.launchArguments = ["-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        return app
    }
    @MainActor private func open(_ app: XCUIApplication, name: String = "members", enter: Bool = true, wait: Bool = true) throws {
        XCTAssertTrue(app.tabBars.buttons["配置"].waitForExistence(timeout: 15)); app.tabBars.buttons["配置"].tap()
        let profile = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@ AND label CONTAINS %@", "profile-row-", "资源准备测试配置")).firstMatch
        try reveal(profile, app: app); profile.tap(); let resources = app.buttons["profile-resources-link"]; try reveal(resources, app: app); resources.tap()
        let resource = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@ AND label CONTAINS %@", "profile-resource-", name)).firstMatch
        try reveal(resource, app: app); resource.tap()
        if enter {
            let members = app.buttons["resource-members-link"]; try reveal(members, app: app); members.tap()
            if wait { try reveal(app.descendants(matching: .any)["prepared-rules-range"].firstMatch, app: app) }
        }
    }
    @MainActor private func revealTextEnd(_ text: XCUIElement, app: XCUIApplication) throws {
        // 完整文本可高于一个视口；尾部证据需滚到最后一行，不能只凭 isHittable。
        for _ in 0..<25 { if text.frame.maxY < app.tabBars.firstMatch.frame.minY - 8 { break }; app.swipeUp() }
        XCTAssertLessThan(text.frame.maxY, app.tabBars.firstMatch.frame.minY)
    }
    @MainActor private func search(_ value: String, app: XCUIApplication) throws {
        let field = app.searchFields.firstMatch; try revealUp(field, app: app); field.tap()
        let clear = field.buttons.matching(NSPredicate(format: "label IN %@", ["Clear text", "清除文本"])).firstMatch
        if clear.exists { clear.tap() }; field.typeText(value + "\n"); XCTAssertEqual(field.value as? String, value)
    }
    @MainActor private func expectLabel(_ element: XCUIElement, contains text: String) {
        expectation(for: NSPredicate(format: "label CONTAINS %@", text), evaluatedWith: element); waitForExpectations(timeout: 12)
    }
    @MainActor private func reveal(_ element: XCUIElement, app: XCUIApplication) throws { try scroll(element, app: app, up: true) }
    @MainActor private func revealUp(_ element: XCUIElement, app: XCUIApplication) throws { try scroll(element, app: app, up: false) }
    @MainActor private func scroll(_ element: XCUIElement, app: XCUIApplication, up: Bool) throws {
        for _ in 0..<40 { if element.exists && element.isHittable { return }; if up { app.swipeUp() } else { app.swipeDown() } }
        let tree = XCTAttachment(string: app.debugDescription); tree.name = "Missing prepared member control"; tree.lifetime = .keepAlways; add(tree)
        XCTFail("准备规则控件未出现"); throw NSError(domain: "VelunePreparedRuleUITests", code: 1)
    }
    @MainActor private func capture(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot()); shot.name = name; shot.lifetime = .keepAlways; add(shot)
    }
}
