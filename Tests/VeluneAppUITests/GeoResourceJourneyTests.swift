import XCTest

final class GeoResourceJourneyTests: XCTestCase {
    @MainActor func testGeoPreparationReopenAndCorruptCandidate() throws { try journey(darkLarge: false) }
    @MainActor func testGeoDarkMaximumTypePreparationReopenAndCorruptCandidate() throws { try journey(darkLarge: true) }

    @MainActor private func journey(darkLarge: Bool) throws {
        let app = XCUIApplication()
        app.launchEnvironment["VELUNE_UI_TEST_ROOT"] = UUID().uuidString
        app.launchEnvironment["VELUNE_UI_TEST_RESOURCES"] = "1"
        app.launchEnvironment["VELUNE_UI_TEST_RESOURCE_GEO"] = "1"
        app.launchArguments = ["-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        if darkLarge {
            app.launchEnvironment["VELUNE_UI_TEST_DARK"] = "1"
            app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
        }
        let suffix = darkLarge ? "dark-large" : "light"
        app.launch(); try open(app)
        capture(app, "Geo-first-viewport-" + suffix)
        try reveal(app.staticTexts["resource-not-prepared"], app: app)
        capture(app, "Geo-unprepared-record-" + suffix)
        try update(app)
        let updated = app.staticTexts["resource-updated"]; try reveal(updated, app: app)
        capture(app, "Geo-prepared-feedback-" + suffix)
        _ = try detail(app, name: "GeoSite.dat", format: "DAT", captureName: "Geo-DAT-" + suffix)
        app.navigationBars.buttons.element(boundBy: 0).tap()
        let digest = try detail(app, name: "Country.mmdb", format: "MMDB", captureName: "Geo-MMDB-" + suffix)
        app.terminate(); app.launchEnvironment["VELUNE_UI_TEST_GEO_BAD_UPDATE"] = "1"
        app.launch(); try open(app)
        XCTAssertEqual(digest, try detail(app, name: "Country.mmdb", format: "MMDB", captureName: "Geo-reopened-" + suffix))
        app.navigationBars.buttons.element(boundBy: 0).tap()
        try update(app)
        let failure = app.staticTexts["resource-error"]; try reveal(failure, app: app)
        XCTAssertTrue(failure.label.contains("未通过校验"), failure.label)
        XCTAssertFalse(app.staticTexts["resource-updated"].exists)
        capture(app, "Geo-corrupt-candidate-" + suffix)
        XCTAssertEqual(digest, try detail(app, name: "Country.mmdb", format: "MMDB", captureName: "Geo-retained-" + suffix))
    }
    @MainActor private func open(_ app: XCUIApplication) throws {
        XCTAssertTrue(app.tabBars.buttons["配置"].waitForExistence(timeout: 15))
        app.tabBars.buttons["配置"].tap()
        let profile = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@ AND label CONTAINS %@", "profile-row-", "资源准备测试配置")).firstMatch
        try reveal(profile, app: app); profile.tap()
        let resource = app.buttons["profile-resources-link"]; try reveal(resource, app: app); resource.tap()
    }
    @MainActor private func update(_ app: XCUIApplication) throws {
        let introduction = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "更新会按这份配置的来源")).firstMatch
        try reveal(introduction, app: app, up: false)
        let update = app.buttons["resource-update"]; try reveal(update, app: app); update.tap()
    }
    @MainActor private func detail(_ app: XCUIApplication, name: String, format: String, captureName: String) throws -> String {
        let row = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@ AND label CONTAINS %@", "profile-resource-", name)).firstMatch
        try reveal(row, app: app)
        XCTAssertTrue(row.label.contains("Geo 数据库") && row.label.contains("数据库已校验"), row.label)
        capture(app, captureName + "-list-row"); row.tap()
        let field = app.descendants(matching: .any)["resource-format"].firstMatch
        try reveal(field, app: app)
        XCTAssertTrue(field.label.contains(format), field.debugDescription)
        capture(app, captureName + "-declaration-viewport")
        let prepared = app.staticTexts["resource-database-prepared"]; try reveal(prepared, app: app)
        XCTAssertFalse(app.buttons["resource-members-link"].exists)
        XCTAssertFalse(app.descendants(matching: .any)["resource-frozen-count"].firstMatch.exists)
        let digest = app.staticTexts["resource-file-digest"]; try reveal(digest, app: app)
        // 大字号摘要仍能容纳在可见区域；按实际几何移动，避免整屏 swipe 把首行推到导航栏后。
        let visibleTop = app.navigationBars.firstMatch.frame.maxY + 8
        let visibleBottom = app.tabBars.firstMatch.frame.minY - 8
        XCTAssertLessThan(digest.frame.height, visibleBottom - visibleTop)
        for _ in 0..<6 {
            let frame = digest.frame
            let delta = frame.minY < visibleTop ? visibleTop - frame.minY : min(0, visibleBottom - frame.maxY)
            if abs(delta) < 2 { break }
            // 小于系统拖动阈值的位移会被当成点击；仍保留上下边界断言。
            let shift = delta > 0 ? max(32, min(200, delta)) : min(-32, max(-200, delta))
            let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: shift)),
                        withVelocity: .slow, thenHoldForDuration: 0.2)
        }
        XCTAssertEqual(digest.label.count, 64)
        XCTAssertGreaterThanOrEqual(digest.frame.minY, visibleTop - 2)
        XCTAssertLessThanOrEqual(digest.frame.maxY, visibleBottom + 2)
        capture(app, captureName + "-verified-digest")
        return digest.label
    }
    @MainActor private func reveal(_ element: XCUIElement, app: XCUIApplication, up: Bool = true) throws {
        for _ in 0..<35 {
            if element.exists && element.isHittable { return }
            if up { app.swipeUp() } else { app.swipeDown() }
        }
        let tree = XCTAttachment(string: app.debugDescription); tree.name = "Geo missing control"; tree.lifetime = .keepAlways; add(tree)
        XCTFail("Geo 控件未出现"); throw NSError(domain: "VeluneGeoResourceUITests", code: 1)
    }
    @MainActor private func capture(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot()); shot.name = name; shot.lifetime = .keepAlways; add(shot)
    }
}
