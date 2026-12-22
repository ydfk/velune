import XCTest

final class BackupSystemFilesTests: XCTestCase {
    @MainActor func testSystemExportCancellationPreservesLibrary() throws {
        let app = try openBackup()
        for _ in 0..<2 {
            try export(app)
            dismissFilePanel(app)
            XCTAssertTrue(app.buttons["backup-export"].waitForExistence(timeout: 10))
            XCTAssertFalse(app.descendants(matching: .any)["backup-export-saved"].firstMatch.exists)
            XCTAssertFalse(app.staticTexts["backup-error"].exists)
        }
        app.segmentedControls["backup-method"].buttons["恢复"].tap()
        app.buttons["backup-choose-file"].tap()
        dismissFilePanel(app)
        XCTAssertTrue(app.buttons["backup-choose-file"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.secureTextFields["backup-import-password"].exists)
        XCTAssertFalse(app.staticTexts["backup-error"].exists)
        try checkRelaunch(app, profiles: 1)
    }
    @MainActor func testSystemSaveImportRestoreAndRelaunch() throws {
        let app = try openBackup()
        let filename = try saveSystemBackup(app)
        let method = app.segmentedControls["backup-method"]
        try reveal(method, in: app, upward: false); method.buttons["恢复"].tap()
        try importAndRestore(app, filename: filename)
        try checkRelaunch(app, profiles: 2)
    }
    @MainActor func testSystemBackupRestoresIntoEmptyLibraryWithoutSelectingProfile() throws {
        let app = try openBackup()
        let filename = try saveSystemBackup(app)
        app.tabBars.buttons["配置"].tap()
        let sourceIDs = profileRowIDs(app)
        XCTAssertEqual(sourceIDs.count, 1)
        app.terminate()
        app.launchEnvironment["VELUNE_UI_TEST_ROOT"] = UUID().uuidString
        app.launchEnvironment.removeValue(forKey: "VELUNE_UI_TEST_OFFLINE")
        app.launch()
        XCTAssertTrue(app.tabBars.buttons["配置"].waitForExistence(timeout: 15)); app.tabBars.buttons["配置"].tap()
        XCTAssertTrue(app.staticTexts["还没有配置"].waitForExistence(timeout: 10))
        XCTAssertTrue(profileRowIDs(app).isEmpty)
        try navigateToBackup(app)
        let restore = app.segmentedControls["backup-method"].buttons["恢复"]
        expectation(for: NSPredicate(format: "selected == true"), evaluatedWith: restore)
        waitForExpectations(timeout: 10)
        XCTAssertFalse(app.buttons["backup-export"].exists)
        try importAndRestore(app, filename: filename)
        let restoredIDs = try checkRelaunch(app, profiles: 1, expectedSelection: "选择配置")
        XCTAssertTrue(sourceIDs.isDisjoint(with: restoredIDs))
    }
    @MainActor private func saveSystemBackup(_ app: XCUIApplication) throws -> String {
        try export(app)
        let filename = "Velune System " + UUID().uuidString
        let name = app.textFields["DOCPicker.filenameTextField"]
        XCTAssertTrue(name.waitForExistence(timeout: 10)); name.tap()
        let previous = try XCTUnwrap(name.value as? String)
        name.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: previous.count))
        name.typeText(filename)
        XCTAssertEqual(name.value as? String, filename)
        let exporter = XCTAttachment(screenshot: app.screenshot()); exporter.name = "Actual system backup save"; exporter.lifetime = .keepAlways; add(exporter)
        let save = app.buttons.matching(NSPredicate(format: "label IN %@", ["保存", "Save"])).firstMatch
        XCTAssertTrue(save.isEnabled); save.tap()
        let saved = app.descendants(matching: .any)["backup-export-saved"].firstMatch
        XCTAssertTrue(saved.waitForExistence(timeout: 15))
        return filename
    }
    @MainActor private func importAndRestore(_ app: XCUIApplication, filename: String) throws {
        app.buttons["backup-choose-file"].tap()
        let browser = app.navigationBars["FullDocumentManagerViewControllerNavigationBar"]
        XCTAssertTrue(browser.waitForExistence(timeout: 15))
        captureHierarchy(app, name: "System backup importer")
        let file = app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH %@", filename)).firstMatch
        XCTAssertTrue(file.waitForExistence(timeout: 15)); file.tap()
        let password = app.secureTextFields.matching(identifier: "backup-import-password").firstMatch
        try reveal(password, in: app); password.tap(); password.typeText("velune test fixture")
        let read = app.buttons["backup-read"]; try reveal(read, in: app); read.tap()
        XCTAssertTrue(app.staticTexts["backup-preview"].waitForExistence(timeout: 15))
        let restore = app.buttons["backup-restore"]; try reveal(restore, in: app); restore.tap()
        let completed = app.descendants(matching: .any)["backup-restored"].firstMatch
        XCTAssertTrue(completed.waitForExistence(timeout: 15))
        let restored = XCTAttachment(screenshot: app.screenshot()); restored.name = "System file restore completed"; restored.lifetime = .keepAlways; add(restored)
    }
    @MainActor private func openBackup() throws -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["VELUNE_UI_TEST_ROOT"] = UUID().uuidString
        app.launchEnvironment["VELUNE_UI_TEST_OFFLINE"] = "1"
        // 不设置受控备份开关：必须经过真实系统文件面板。
        app.launchArguments = ["-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        app.launch()
        try navigateToBackup(app)
        return app
    }
    @MainActor private func navigateToBackup(_ app: XCUIApplication) throws {
        XCTAssertTrue(app.tabBars.buttons["设置"].waitForExistence(timeout: 15)); app.tabBars.buttons["设置"].tap()
        let link = app.buttons["backup-settings-link"]
        XCTAssertTrue(link.waitForExistence(timeout: 10)); link.tap()
    }
    @MainActor private func export(_ app: XCUIApplication) throws {
        for id in ["backup-export-password", "backup-export-confirmation"] {
            let field = app.secureTextFields.matching(identifier: id).firstMatch
            try reveal(field, in: app); field.tap(); field.typeText("velune test fixture")
        }
        let generate = app.buttons["backup-export"]; try reveal(generate, in: app)
        XCTAssertTrue(generate.isEnabled); generate.tap()
        XCTAssertTrue(app.otherElements["Browse View (Picker)"].waitForExistence(timeout: 20))
    }
    @MainActor private func dismissFilePanel(_ app: XCUIApplication) {
        let bar = app.navigationBars["FullDocumentManagerViewControllerNavigationBar"]
        XCTAssertTrue(bar.waitForExistence(timeout: 15))
        // 系统面板支持向下拖动取消，不依赖其 Cancel 代理被识别成 Button。
        bar.swipeDown()
        let gone = NSPredicate(format: "exists == false")
        expectation(for: gone, evaluatedWith: bar)
        waitForExpectations(timeout: 10)
    }
    @discardableResult @MainActor private func checkRelaunch(_ app: XCUIApplication, profiles: Int, expectedSelection: String = "Node UI fixture") throws -> Set<String> {
        app.terminate(); app.launch()
        XCTAssertTrue(app.tabBars.buttons["配置"].waitForExistence(timeout: 15)); app.tabBars.buttons["配置"].tap()
        let rows = profileRowIDs(app)
        XCTAssertEqual(rows.count, profiles)
        app.tabBars.buttons["概览"].tap()
        let selected = app.descendants(matching: .any).matching(identifier: "overview-profile-summary").firstMatch
        try reveal(selected, in: app)
        XCTAssertTrue(selected.label.contains(expectedSelection) || (selected.value as? String)?.contains(expectedSelection) == true)
        return rows
    }
    @MainActor private func profileRowIDs(_ app: XCUIApplication) -> Set<String> {
        Set(app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "profile-row-")).allElementsBoundByIndex.map(\.identifier))
    }
    @MainActor private func reveal(_ target: XCUIElement, in app: XCUIApplication, upward: Bool = true) throws {
        for _ in 0..<12 {
            if target.exists && target.isHittable { return }
            if upward { app.swipeUp() } else { app.swipeDown() }
        }
        XCTFail("无法滚动到系统文件测试控件：\(target.identifier)")
        throw NSError(domain: "VeluneSystemFileUITests", code: 1)
    }
    @MainActor private func captureHierarchy(_ app: XCUIApplication, name: String) {
        let tree = XCTAttachment(string: app.debugDescription); tree.name = name; tree.lifetime = .keepAlways; add(tree)
    }
}
