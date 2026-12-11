import XCTest

final class ConnectionJourneyTests: XCTestCase {
    @MainActor func testConnectionsSearchPagesDetailAndClose() throws { try journey(darkLarge: false) }
    @MainActor func testConnectionsDarkMaximumType() throws { try journey(darkLarge: true) }
    @MainActor func testDisconnectedConnectionsDoNotInventStatistics() throws {
        let app = application(core: false, fixture: false); app.launch(); try open(app)
        XCTAssertTrue(app.staticTexts["尚未连接"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.descendants(matching: .any)["connections-total"].firstMatch.exists)
        capture(app, "Connections disconnected")
    }
    @MainActor func testActualLocalCoreReportsEmptyConnections() throws {
        let app = application(core: true, fixture: false); app.launch(); try open(app)
        let total = app.descendants(matching: .any)["connections-total"].firstMatch
        XCTAssertTrue(total.waitForExistence(timeout: 15)); XCTAssertTrue(total.label.hasSuffix("0"))
        let empty = app.staticTexts["当前没有活跃连接"]; try reveal(empty, app: app)
        XCTAssertTrue(app.staticTexts["本地内核测试，不建立系统隧道。"].exists)
        capture(app, "Connections actual local core empty")
    }
    @MainActor func testConnectionReadFailureDoesNotBecomeEmptySuccess() throws {
        let app = application(core: true, fixture: true)
        app.launchEnvironment["VELUNE_UI_TEST_CONNECTION_FAILURE"] = "1"
        app.launch(); try open(app)
        let error = app.staticTexts["connections-error"]; try reveal(error, app: app)
        XCTAssertTrue(error.exists)
        XCTAssertFalse(app.staticTexts["当前没有活跃连接"].exists)
        XCTAssertFalse(app.descendants(matching: .any)["connections-total"].firstMatch.exists)
        capture(app, "Connections read failure")
    }
    @MainActor private func journey(darkLarge: Bool) throws {
        let app = application(core: true, fixture: true)
        if darkLarge {
            app.launchEnvironment["VELUNE_UI_TEST_DARK"] = "1"
            app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
        }
        app.launch(); try open(app)
        let total = app.descendants(matching: .any)["connections-total"].firstMatch
        XCTAssertTrue(total.waitForExistence(timeout: 15)); XCTAssertTrue(total.label.hasSuffix("40"))
        let automatic = app.switches["connections-auto"].firstMatch
        try reveal(automatic, app: app); automatic.tap()
        capture(app, darkLarge ? "Connections overview dark large" : "Connections overview light")
        let more = app.buttons["connections-more"]; try reveal(more, app: app); more.tap()
        let loaded = app.buttons["connection-00000011-0000-4000-8000-000000000001"]
        try reveal(loaded, app: app); XCTAssertTrue(loaded.exists)
        capture(app, darkLarge ? "Connections loaded page dark large" : "Connections loaded page light")
        let search = app.searchFields.firstMatch
        for _ in 0..<30 { if search.exists && search.isHittable { break }; app.swipeDown() }
        XCTAssertTrue(search.isHittable); search.tap(); search.typeText("echo.velune.test\n")
        let target = app.buttons["connection-00000001-0000-4000-8000-000000000001"]
        try reveal(target, app: app); target.tap()
        let rule = app.descendants(matching: .any)["connection-rule"].firstMatch
        try reveal(rule, app: app); XCTAssertTrue(rule.label.contains("DomainSuffix"))
        capture(app, darkLarge ? "Connection detail dark large" : "Connection detail light")
        let close = app.buttons["connection-close"]; try reveal(close, app: app); close.tap()
        let sheet = app.alerts.firstMatch
        XCTAssertTrue(sheet.waitForExistence(timeout: 5))
        capture(app, darkLarge ? "Connection confirmation dark large" : "Connection confirmation light")
        sheet.buttons["取消"].tap()
        XCTAssertFalse(app.descendants(matching: .any)["connection-closed"].firstMatch.exists)
        close.tap(); XCTAssertTrue(sheet.waitForExistence(timeout: 5)); sheet.buttons["断开此连接"].tap()
        let closed = app.staticTexts["connection-closed"]
        XCTAssertTrue(closed.waitForExistence(timeout: 10))
        app.swipeUp(); try reveal(closed, app: app)
        capture(app, darkLarge ? "Connection closed dark large" : "Connection closed light")
        app.navigationBars.buttons.element(boundBy: 0).tap()
        let empty = app.staticTexts["没有匹配的连接"]; try reveal(empty, app: app)
        XCTAssertTrue(empty.exists)
    }
    @MainActor private func application(core: Bool, fixture: Bool) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["VELUNE_UI_TEST_ROOT"] = UUID().uuidString
        if core { app.launchEnvironment["VELUNE_UI_TEST_NODES"] = "1" }
        if fixture { app.launchEnvironment["VELUNE_UI_TEST_CONNECTIONS"] = "1" }
        app.launchArguments = ["-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        return app
    }
    @MainActor private func open(_ app: XCUIApplication) throws {
        let link = app.buttons["active-connections-link"]
        try reveal(link, app: app); link.tap()
    }
    @MainActor private func reveal(_ element: XCUIElement, app: XCUIApplication) throws {
        for _ in 0..<30 {
            if element.exists && element.isHittable { return }
            app.swipeUp()
        }
        if element.exists && element.isHittable { return }
        let tree = XCTAttachment(string: app.debugDescription); tree.lifetime = .keepAlways; add(tree)
        XCTFail("连接控件未出现：\(element.identifier)")
        throw NSError(domain: "VeluneConnectionUITests", code: 1)
    }
    @MainActor private func capture(_ app: XCUIApplication, _ name: String) {
        let image = XCTAttachment(screenshot: app.screenshot()); image.name = name; image.lifetime = .keepAlways; add(image)
    }
}
