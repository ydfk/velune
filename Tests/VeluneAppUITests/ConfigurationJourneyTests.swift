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
        let tab = app.tabBars.buttons["节点"]
        XCTAssertTrue(tab.waitForExistence(timeout: 15))
        tab.tap()
        XCTAssertTrue(app.staticTexts["合成配置测试，不建立系统隧道。"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["Choice"].waitForExistence(timeout: 10))
        let mode = app.buttons["proxy-mode"]
        XCTAssertTrue(mode.waitForExistence(timeout: 5))
        mode.tap()
        app.buttons["全局"].tap()
        XCTAssertTrue(mode.waitForExistence(timeout: 5))
        XCTAssertTrue(mode.label.contains("全局") || (mode.value as? String)?.contains("全局") == true)
        app.staticTexts["Choice"].tap()
        let node = app.buttons["选择 B"]
        XCTAssertTrue(node.waitForExistence(timeout: 10))
        node.tap()
        let selected = app.descendants(matching: .any)["current-node"].firstMatch
        let acknowledged = NSPredicate(format: "value == %@", "B")
        expectation(for: acknowledged, evaluatedWith: selected)
        waitForExpectations(timeout: 10)
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "Synthetic core choice B acknowledged"
        screenshot.lifetime = .keepAlways
        add(screenshot)
        app.terminate()
        app.launch()
        XCTAssertTrue(app.tabBars.buttons["节点"].waitForExistence(timeout: 15))
        app.tabBars.buttons["节点"].tap()
        let restoredMode = app.buttons["proxy-mode"]
        let global = NSPredicate(format: "label CONTAINS %@ OR value CONTAINS %@", "全局", "全局")
        expectation(for: global, evaluatedWith: restoredMode)
        waitForExpectations(timeout: 10)
        app.staticTexts["Choice"].tap()
        let restoredNode = app.descendants(matching: .any)["current-node"].firstMatch
        expectation(for: acknowledged, evaluatedWith: restoredNode)
        waitForExpectations(timeout: 10)
        XCTAssertTrue(app.staticTexts["合成配置测试，不建立系统隧道。"].exists)
        let restoredScreenshot = XCTAttachment(screenshot: app.screenshot())
        restoredScreenshot.name = "Synthetic core choice B restored after relaunch"
        restoredScreenshot.lifetime = .keepAlways
        add(restoredScreenshot)
    }
}
