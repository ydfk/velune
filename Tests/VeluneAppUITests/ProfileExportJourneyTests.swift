import XCTest

final class ProfileExportJourneyTests: XCTestCase {
    @MainActor func testSystemYAMLSaveImportReopenAndShareCancellation() throws {
        let app = application(darkLarge: false); app.launch()
        try profiles(app)
        let originalIDs = rowIDs(app); XCTAssertEqual(originalIDs.count, 1)
        try openExport(app, profile: "Node UI fixture")
        capture(app, "YAML-export-first-viewport-light")
        let digest = try checksum(app, name: "YAML-export-original-digest-light")
        try saveButton(app).tap()
        let field = app.textFields["DOCPicker.filenameTextField"]
        XCTAssertTrue(field.waitForExistence(timeout: 15))
        let filename = "Velune YAML " + UUID().uuidString
        field.tap(); let previous = try XCTUnwrap(field.value as? String)
        field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: previous.count)); field.typeText(filename)
        XCTAssertEqual(field.value as? String, filename)
        capture(app, "YAML-export-actual-system-save")
        let save = app.buttons.matching(NSPredicate(format: "label IN %@", ["保存", "Save"])).firstMatch
        XCTAssertTrue(save.isEnabled); save.tap()
        let saved = app.staticTexts["profile-export-saved"]; try reveal(saved, app: app)
        XCTAssertTrue(saved.label.contains(filename) && saved.label.hasSuffix(".yaml"), saved.label)
        capture(app, "YAML-export-saved-feedback-light")
        back(app); back(app)
        XCTAssertEqual(rowIDs(app), originalIDs)
        app.buttons["import-profile"].tap()
        app.segmentedControls["import-method"].buttons["文件"].tap()
        let name = app.textFields["import-name"]; name.tap(); name.typeText("导出回读")
        app.buttons["选择 YAML 文件"].tap()
        XCTAssertTrue(app.navigationBars["FullDocumentManagerViewControllerNavigationBar"].waitForExistence(timeout: 15))
        let file = app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH %@", filename)).firstMatch
        XCTAssertTrue(file.waitForExistence(timeout: 15)); file.tap()
        app.buttons["import-confirm"].tap()
        let copy = profileRow(app, "导出回读"); XCTAssertTrue(copy.waitForExistence(timeout: 20))
        XCTAssertEqual(rowIDs(app).count, 2)
        try openExport(app, profile: "导出回读")
        XCTAssertEqual(digest, try checksum(app, name: "YAML-export-imported-digest-light"))
        try shareAndCancel(app, name: "YAML-export-system-share-light")
        XCTAssertFalse(app.staticTexts["profile-export-error"].exists)
        XCTAssertFalse(app.staticTexts["profile-export-saved"].exists)
        app.terminate(); app.launchEnvironment.removeValue(forKey: "VELUNE_UI_TEST_OFFLINE"); app.launch()
        try profiles(app); XCTAssertEqual(rowIDs(app).count, 2); XCTAssertTrue(originalIDs.isSubset(of: rowIDs(app)))
        try openExport(app, profile: "导出回读")
        XCTAssertEqual(digest, try checksum(app, name: "YAML-export-reopened-digest-light"))
    }

    @MainActor func testDarkMaximumTypeSystemExportAndShareCancellation() throws {
        let app = application(darkLarge: true); app.launch(); try profiles(app)
        let originalIDs = rowIDs(app)
        try openExport(app, profile: "Node UI fixture")
        capture(app, "YAML-export-first-viewport-dark-large")
        _ = try checksum(app, name: "YAML-export-digest-dark-large")
        for _ in 0..<2 {
            try saveButton(app).tap()
            let panel = app.navigationBars["FullDocumentManagerViewControllerNavigationBar"]
            XCTAssertTrue(panel.waitForExistence(timeout: 15))
            capture(app, "YAML-export-system-cancel-dark-large")
            // 最大字号时导航栏含搜索框；从栏上方的面板边缘拖动，避免拖动搜索内容。
            let start = app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: app.frame.midX, dy: panel.frame.minY - 10))
            start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: 400)),
                        withVelocity: .slow, thenHoldForDuration: 0.2)
            if panel.exists {
                let back = panel.buttons["BackButton"]
                if back.exists { back.tap() }
                let cancel = panel.descendants(matching: .any).matching(NSPredicate(format: "label IN %@", ["取消", "Cancel"])).firstMatch
                XCTAssertTrue(cancel.waitForExistence(timeout: 5)); cancel.tap()
            }
            expectation(for: NSPredicate(format: "exists == false"), evaluatedWith: panel); waitForExpectations(timeout: 10)
            XCTAssertFalse(app.staticTexts["profile-export-saved"].exists)
            XCTAssertFalse(app.staticTexts["profile-export-error"].exists)
        }
        try shareAndCancel(app, name: "YAML-export-system-share-dark-large")
        back(app); back(app); XCTAssertEqual(rowIDs(app), originalIDs)
        app.terminate(); app.launchEnvironment.removeValue(forKey: "VELUNE_UI_TEST_OFFLINE"); app.launch()
        try profiles(app); XCTAssertEqual(rowIDs(app), originalIDs)
    }

    @MainActor private func application(darkLarge: Bool) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["VELUNE_UI_TEST_ROOT"] = UUID().uuidString
        app.launchEnvironment["VELUNE_UI_TEST_OFFLINE"] = "1"
        app.launchEnvironment["VELUNE_UI_TEST_YAML_EXPORT"] = "1"
        app.launchArguments = ["-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        if darkLarge {
            app.launchEnvironment["VELUNE_UI_TEST_DARK"] = "1"
            app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
        }
        return app
    }
    @MainActor private func profiles(_ app: XCUIApplication) throws {
        XCTAssertTrue(app.tabBars.buttons["配置"].waitForExistence(timeout: 15)); app.tabBars.buttons["配置"].tap()
    }
    @MainActor private func profileRow(_ app: XCUIApplication, _ name: String) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@ AND label CONTAINS %@", "profile-row-", name)).firstMatch
    }
    @MainActor private func rowIDs(_ app: XCUIApplication) -> Set<String> {
        Set(app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "profile-row-")).allElementsBoundByIndex.map(\.identifier))
    }
    @MainActor private func openExport(_ app: XCUIApplication, profile: String) throws {
        let row = profileRow(app, profile); try reveal(row, app: app); row.tap()
        let manage = app.buttons["管理与分享"]; try reveal(manage, app: app); manage.tap()
        let link = app.buttons["profile-export-link"]; try reveal(link, app: app); link.tap()
        XCTAssertTrue(app.navigationBars["导出与分享"].waitForExistence(timeout: 15))
    }
    @MainActor private func saveButton(_ app: XCUIApplication) throws -> XCUIElement {
        let button = app.buttons["profile-export-save"]; try reveal(button, app: app); return button
    }
    @MainActor private func shareAndCancel(_ app: XCUIApplication, name: String) throws {
        let share = app.buttons["profile-export-share"]; try reveal(share, app: app); share.tap()
        let region = app.otherElements["PopoverDismissRegion"]
        let popover = app.popovers.firstMatch
        XCTAssertTrue(region.waitForExistence(timeout: 15)); XCTAssertTrue(popover.exists)
        capture(app, name)
        // 系统分享是 popover；只点击其外侧留白，不触碰接收方或分享服务。
        let frame = popover.frame
        XCTAssertGreaterThan(frame.minX - app.frame.minX, 1)
        let outside = CGVector(dx: (frame.minX + app.frame.minX) / 2, dy: frame.midY)
        app.coordinate(withNormalizedOffset: .zero).withOffset(outside).tap()
        expectation(for: NSPredicate(format: "exists == false"), evaluatedWith: popover); waitForExpectations(timeout: 10)
        XCTAssertTrue(share.waitForExistence(timeout: 10))
    }
    @MainActor private func checksum(_ app: XCUIApplication, name: String) throws -> String {
        let digest = app.staticTexts["profile-export-digest"]; try reveal(digest, app: app)
        let top = app.navigationBars.firstMatch.frame.maxY + 8, bottom = app.tabBars.firstMatch.frame.minY - 8
        XCTAssertLessThan(digest.frame.height, bottom - top)
        for _ in 0..<6 {
            let frame = digest.frame
            let delta = frame.minY < top ? top - frame.minY : min(0, bottom - frame.maxY)
            if abs(delta) < 2 { break }
            let shift = delta > 0 ? max(32, min(200, delta)) : min(-32, max(-200, delta))
            let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: shift)), withVelocity: .slow, thenHoldForDuration: 0.2)
        }
        XCTAssertEqual(digest.label.count, 64)
        XCTAssertGreaterThanOrEqual(digest.frame.minY, top - 2); XCTAssertLessThanOrEqual(digest.frame.maxY, bottom + 2)
        capture(app, name); return digest.label
    }
    @MainActor private func back(_ app: XCUIApplication) { app.navigationBars.buttons.element(boundBy: 0).tap() }
    @MainActor private func reveal(_ element: XCUIElement, app: XCUIApplication) throws {
        for _ in 0..<30 {
            if element.exists && element.isHittable { return }
            app.swipeUp()
        }
        let tree = XCTAttachment(string: app.debugDescription); tree.name = "YAML export missing control"; tree.lifetime = .keepAlways; add(tree)
        XCTFail("无法找到原文导出控件"); throw NSError(domain: "VeluneExportUITests", code: 1)
    }
    @MainActor private func capture(_ app: XCUIApplication, _ name: String) {
        let item = XCTAttachment(screenshot: app.screenshot()); item.name = name; item.lifetime = .keepAlways; add(item)
    }
}
