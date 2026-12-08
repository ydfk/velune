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
