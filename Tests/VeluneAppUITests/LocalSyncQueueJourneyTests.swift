import XCTest

final class LocalSyncQueueJourneyTests: XCTestCase {
    @MainActor func testHistoricalRecordCountsAndRelaunch() throws { try history(darkLarge: false) }
    @MainActor func testHistoricalRecordCountsDarkLargeType() throws { try history(darkLarge: true) }
    @MainActor func testUnconfiguredBuildCanInspectEmptyLocalHistory() throws {
        let app = application(seed: false); app.launch(); try open(app)
        XCTAssertTrue(app.staticTexts["queue-global-frozen"].waitForExistence(timeout: 15))
        assertValue(app.staticTexts["queue-global-frozen"], "0 / 128")
        XCTAssertTrue(app.staticTexts["还没有同步记录"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.staticTexts["queue-incomplete"].exists)
        capture(app, name: "Local queue empty")
    }
    @MainActor func testUnreadableNamespaceIsReportedWithoutHidingHealthyRecords() throws {
        let app = application(seed: true)
        app.launchEnvironment["VELUNE_UI_TEST_QUEUE_UNREADABLE"] = "1"
        app.launch(); try open(app)
        let incomplete = app.descendants(matching: .any)["queue-incomplete"].firstMatch
        try reveal(incomplete, app: app, hit: false)
        XCTAssertTrue(incomplete.waitForExistence(timeout: 15))
        assertValue(app.staticTexts["queue-global-frozen"], "2 / 128")
        let broken = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "queue-history-space-transport.")).firstMatch
        try reveal(broken, app: app); broken.tap()
        let message = app.staticTexts["本机传输库暂无法读取，原有记录继续保留。"]
        try reveal(message, app: app, hit: false); XCTAssertTrue(message.exists)
        XCTAssertFalse(app.staticTexts["queue-queued"].exists)
        capture(app, name: "Local queue unreadable namespace")
    }
    @MainActor private func history(darkLarge: Bool) throws {
        let app = application(seed: true)
        if darkLarge {
            app.launchEnvironment["VELUNE_UI_TEST_DARK"] = "1"
            app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
        }
        app.launch(); try open(app)
        let global = app.staticTexts["queue-global-frozen"]
        try reveal(global, app: app, hit: false)
        XCTAssertTrue(global.waitForExistence(timeout: 15)); assertValue(global, "2 / 128")
        XCTAssertFalse(app.descendants(matching: .any)["queue-incomplete"].firstMatch.exists)
        capture(app, name: darkLarge ? "Local queue overview dark large" : "Local queue overview light")
        let old = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "queue-history-space-library.")).firstMatch
        try reveal(old, app: app); let identity = old.identifier; old.tap()
        for (id, value) in [("queue-memberships", "2"), ("queue-later-changes", "1"), ("queue-frozen", "2")] {
            let item = app.staticTexts[id]; try reveal(item, app: app, hit: false); assertValue(item, value)
        }
        capture(app, name: darkLarge ? "Local library queue dark large" : "Local library queue light")
        for id in ["queue-queued", "queue-received", "queue-receipts", "queue-blocked"] {
            let item = app.staticTexts[id]; try reveal(item, app: app, hit: false); assertValue(item, "1")
        }
        capture(app, name: darkLarge ? "Local transport queue dark large" : "Local transport queue light")
        let explanation = app.staticTexts["queue-freeze-explanation"]
        XCTAssertTrue(explanation.exists)
        for _ in 0..<24 {
            if explanation.isHittable { break }
            app.swipeDown()
        }
        XCTAssertTrue(explanation.isHittable)
        capture(app, name: darkLarge ? "Local queue explanation dark large" : "Local queue explanation light")
        app.terminate(); app.launch(); try open(app)
        try reveal(global, app: app, hit: false); assertValue(global, "2 / 128")
        let retained = app.buttons.matching(NSPredicate(format: "identifier == %@", identity)).firstMatch; try reveal(retained, app: app); XCTAssertTrue(retained.exists)
    }
    @MainActor private func application(seed: Bool) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["VELUNE_UI_TEST_ROOT"] = UUID().uuidString
        if seed {
            app.launchEnvironment["VELUNE_UI_TEST_OFFLINE"] = "1"
            app.launchEnvironment["VELUNE_UI_TEST_LOCAL_QUEUES"] = "1"
        }
        app.launchArguments = ["-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        return app
    }
    @MainActor private func open(_ app: XCUIApplication) throws {
        XCTAssertTrue(app.tabBars.buttons["设置"].waitForExistence(timeout: 15)); app.tabBars.buttons["设置"].tap()
        let entry = app.buttons["local-sync-records-link"]
        XCTAssertTrue(entry.waitForExistence(timeout: 15)); entry.tap()
    }
    @MainActor private func reveal(_ element: XCUIElement, app: XCUIApplication, hit: Bool = true) throws {
        for _ in 0..<24 {
            if element.exists && (!hit || element.isHittable) { return }
            app.swipeUp()
        }
        if element.exists && (!hit || element.isHittable) { return }
        XCTFail("本机记录控件未出现：\(element.identifier)")
        throw NSError(domain: "VeluneQueueUITests", code: 1)
    }
    // SwiftUI 会把 LabeledContent 的标题和值合并成一条无障碍标签。
    @MainActor private func assertValue(_ element: XCUIElement, _ expected: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(element.label == expected || element.label.hasSuffix(", " + expected), "实际标签：\(element.label)", file: file, line: line)
    }
    @MainActor private func capture(_ app: XCUIApplication, name: String) {
        let image = XCTAttachment(screenshot: app.screenshot()); image.name = name; image.lifetime = .keepAlways; add(image)
    }
}
