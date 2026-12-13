import XCTest

final class MRSResourceJourneyTests: XCTestCase {
    @MainActor func testMRSPrepareReopenAndCorruptUpdateRetainsRules() throws { try journey(darkLarge: false) }
    @MainActor func testMRSDarkMaximumTypePrepareReopenAndCorruptUpdateRetainsRules() throws { try journey(darkLarge: true) }

    @MainActor private func journey(darkLarge: Bool) throws {
        let app = XCUIApplication()
        app.launchEnvironment["VELUNE_UI_TEST_ROOT"] = UUID().uuidString
        app.launchEnvironment["VELUNE_UI_TEST_RESOURCES"] = "1"
        app.launchEnvironment["VELUNE_UI_TEST_RESOURCE_MRS"] = "1"
        app.launchEnvironment["VELUNE_UI_TEST_MRS_BAD_UPDATE"] = "1"
        app.launchEnvironment["VELUNE_UI_TEST_RESOURCE_PREPARED"] = "1"
        app.launchArguments = ["-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        if darkLarge {
            app.launchEnvironment["VELUNE_UI_TEST_DARK"] = "1"
            app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
        }
        let suffix = darkLarge ? "dark-large" : "light"
        app.launch(); try open(app)
        let original = try detail(app, captureName: "MRS-format-" + suffix)
        try member(app, captureName: "MRS-rule-" + suffix)
        app.terminate(); app.launch(); try open(app)
        XCTAssertEqual(original, try detail(app, captureName: "MRS-reopened-" + suffix))
        app.navigationBars.buttons.element(boundBy: 0).tap()
        // 大字号时操作区位于长说明之后，先回到说明，再向下找操作按钮。
        let introduction = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "更新会按这份配置的来源")).firstMatch
        try reveal(introduction, app: app, up: false)
        let update = app.buttons["resource-update"]; try reveal(update, app: app); update.tap()
        let failure = app.staticTexts["resource-error"]; try reveal(failure, app: app)
        XCTAssertTrue(failure.label.contains("未通过校验"), failure.label)
        XCTAssertFalse(app.staticTexts["resource-updated"].exists)
        capture(app, "MRS-bad-candidate-" + suffix)
        XCTAssertEqual(original, try detail(app, captureName: "MRS-retained-" + suffix))
        try member(app, captureName: "MRS-retained-rule-" + suffix)
    }
    @MainActor private func open(_ app: XCUIApplication) throws {
        XCTAssertTrue(app.tabBars.buttons["配置"].waitForExistence(timeout: 15))
        app.tabBars.buttons["配置"].tap()
        let profile = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@ AND label CONTAINS %@", "profile-row-", "资源准备测试配置")).firstMatch
        try reveal(profile, app: app); profile.tap()
        let resource = app.buttons["profile-resources-link"]; try reveal(resource, app: app); resource.tap()
    }
    @MainActor private func detail(_ app: XCUIApplication, captureName: String) throws -> String {
        let resource = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@ AND label CONTAINS %@", "profile-resource-", "domains")).firstMatch
        try reveal(resource, app: app); resource.tap()
        let format = app.descendants(matching: .any)["resource-format"].firstMatch
        try reveal(format, app: app)
        XCTAssertTrue(format.label.contains("MRS"), format.debugDescription)
        capture(app, captureName)
        let count = app.descendants(matching: .any)["resource-frozen-count"].firstMatch
        try reveal(count, app: app); XCTAssertTrue(count.label.hasSuffix("2"), count.label)
        let digest = app.staticTexts["resource-file-digest"]; try reveal(digest, app: app)
        for _ in 0..<4 {
            if digest.frame.maxY < app.tabBars.firstMatch.frame.minY - 8 { break }
            app.swipeUp()
        }
        XCTAssertLessThan(digest.frame.maxY, app.tabBars.firstMatch.frame.minY)
        XCTAssertEqual(digest.label.count, 64)
        capture(app, captureName + "-digest")
        return digest.label
    }
    @MainActor private func member(_ app: XCUIApplication, captureName: String) throws {
        let members = app.buttons["resource-members-link"]; try reveal(members, app: app, up: false); members.tap()
        let first = app.buttons["prepared-rule-0"]; try reveal(first, app: app)
        XCTAssertTrue(first.label.contains("+.echo.velune.test")); first.tap()
        let content = app.staticTexts["prepared-text-content"]; try reveal(content, app: app)
        XCTAssertEqual(content.label, "+.echo.velune.test")
        capture(app, captureName)
    }
    @MainActor private func reveal(_ element: XCUIElement, app: XCUIApplication, up: Bool = true) throws {
        for _ in 0..<35 {
            if element.exists && element.isHittable { return }
            if up { app.swipeUp() } else { app.swipeDown() }
        }
        let tree = XCTAttachment(string: app.debugDescription)
        tree.name = "MRS missing control"; tree.lifetime = .keepAlways; add(tree)
        XCTFail("MRS 控件未出现")
        throw NSError(domain: "VeluneMRSResourceUITests", code: 1)
    }
    @MainActor private func capture(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name; shot.lifetime = .keepAlways; add(shot)
    }
}
