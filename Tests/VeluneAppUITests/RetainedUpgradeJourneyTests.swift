import XCTest

final class RetainedUpgradeJourneyTests: XCTestCase {
    @MainActor func testHistoricalLibraryAndTransportRemainReadable() throws {
        guard let root = ProcessInfo.processInfo.environment["VELUNE_UPGRADE_ROOT"], UUID(uuidString: root) != nil else {
            throw XCTSkip("仅由 verify-retained-upgrade.py 提供历史库隔离根目录时执行。")
        }
        let app = XCUIApplication()
        app.launchEnvironment["VELUNE_UI_TEST_ROOT"] = root
        // 不启用任何自动建库夹具或合成传输，直接打开历史版本写入的目录。
        app.launchArguments = ["-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        app.launch()
        XCTAssertTrue(app.tabBars.buttons["配置"].waitForExistence(timeout: 15)); app.tabBars.buttons["配置"].tap()
        XCTAssertTrue(app.staticTexts["Upgrade later edit"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["Upgrade local only"].exists)
        XCTAssertFalse(app.staticTexts["Upgrade deleted"].exists)
        app.tabBars.buttons["设置"].tap()
        let entry = app.buttons["local-sync-records-link"]
        XCTAssertTrue(entry.waitForExistence(timeout: 10)); entry.tap()
        try value(app, "queue-global-frozen", "2 / 128")
        XCTAssertFalse(app.descendants(matching: .any)["queue-incomplete"].firstMatch.exists)
        let old = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "queue-history-space-library.")).firstMatch
        try reveal(old, app: app); old.tap()
        for (id, expected) in [("queue-memberships", "2"), ("queue-later-changes", "2"), ("queue-later-deletions", "1"), ("queue-frozen", "2"),
                               ("queue-queued", "1"), ("queue-received", "1"), ("queue-receipts", "1"), ("queue-blocked", "1")] {
            try value(app, id, expected)
        }
        let image = XCTAttachment(screenshot: app.screenshot()); image.name = "Historical upgrade local transport"; image.lifetime = .keepAlways; add(image)
        app.terminate()
    }
    @MainActor private func value(_ app: XCUIApplication, _ id: String, _ expected: String) throws {
        let item = app.staticTexts[id]; try reveal(item, app: app)
        XCTAssertTrue(item.label == expected || item.label.hasSuffix(", " + expected), "实际标签：\(item.label)")
    }
    @MainActor private func reveal(_ element: XCUIElement, app: XCUIApplication) throws {
        for _ in 0..<24 {
            if element.exists && element.isHittable { return }
            app.swipeUp()
        }
        if element.exists && element.isHittable { return }
        XCTFail("历史升级控件未出现：\(element.identifier)")
        throw NSError(domain: "VeluneUpgradeUITests", code: 1)
    }
}
