import XCTest

final class LogJourneyTests: XCTestCase {
    @MainActor func testActualCoreLogsSaveDiagnosticAndClear() throws {
        let app = application(core: true, fixture: false)
        let root = try XCTUnwrap(app.launchEnvironment["VELUNE_UI_TEST_ROOT"])
        app.launchEnvironment["VELUNE_UI_TEST_SYSTEM_DIAGNOSTIC"] = "1"
        app.launch(); try open(app)
        capture(app, "Log first viewport")
        let loaded = app.descendants(matching: .any)["log-loaded"].firstMatch
        try reveal(loaded, app: app); XCTAssertTrue(loaded.exists)
        let automatic = app.switches["log-auto"].firstMatch; try reveal(automatic, app: app); automatic.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)).tap()
        XCTAssertEqual(automatic.value as? String, "0")
        capture(app, "Actual core log overview light")
        let entry = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "log-entry-")).firstMatch
        try reveal(entry, app: app); entry.tap()
        XCTAssertTrue(app.navigationBars["事件摘要"].waitForExistence(timeout: 5)); capture(app, "Actual core log detail light")
        app.navigationBars.buttons.element(boundBy: 0).tap()
        let preview = app.buttons["diagnostic-preview"]; try reveal(preview, app: app); preview.tap()
        XCTAssertTrue(app.navigationBars["诊断摘要预览"].waitForExistence(timeout: 5)); capture(app, "Actual diagnostic preview light")
        let save = app.buttons["diagnostic-save"]; try reveal(save, app: app); save.tap()
        XCTAssertTrue(app.otherElements["Browse View (Picker)"].waitForExistence(timeout: 15))
        let field = app.textFields["DOCPicker.filenameTextField"]
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        let filename = "Velune Diagnostic Test " + root
        XCTAssertTrue((field.value as? String)?.hasPrefix(filename) == true)
        capture(app, "Actual diagnostic system save")
        let confirm = app.buttons.matching(NSPredicate(format: "label IN %@", ["保存", "Save"])).firstMatch
        XCTAssertTrue(confirm.isEnabled); confirm.tap()
        let notice = app.staticTexts["已保存诊断摘要。"]
        XCTAssertTrue(notice.waitForExistence(timeout: 15))
        let metadata = XCTAttachment(string: filename + ".json"); metadata.name = "Saved diagnostic filename"; metadata.lifetime = .keepAlways; add(metadata)
        app.navigationBars.buttons.element(boundBy: 0).tap()
        let level = app.buttons["log-level"].firstMatch
        for _ in 0..<20 { if level.exists && level.isHittable { break }; app.swipeDown() }
        XCTAssertTrue(level.isHittable); level.tap()
        let errorLevel = app.buttons["错误"].firstMatch
        XCTAssertTrue(errorLevel.waitForExistence(timeout: 5)); errorLevel.tap()
        capture(app, "Log level selection result")
        let state = XCTAttachment(string: app.debugDescription); state.name = "After log level selection"; state.lifetime = .keepAlways; add(state)
        XCTAssertTrue(level.label.contains("错误"), level.debugDescription)
        let filtered = app.staticTexts["还没有此级别的摘要"]; try reveal(filtered, app: app); XCTAssertTrue(filtered.exists)
        for _ in 0..<20 { if level.exists && level.isHittable { break }; app.swipeDown() }
        level.tap(); let info = app.buttons["信息"].firstMatch
        XCTAssertTrue(info.waitForExistence(timeout: 5)); info.tap()
        let clear = app.buttons["log-clear"]; try reveal(clear, app: app); clear.tap()
        XCTAssertTrue(app.alerts.firstMatch.waitForExistence(timeout: 5)); app.alerts.buttons["取消"].tap()
        clear.tap(); XCTAssertTrue(app.alerts.firstMatch.waitForExistence(timeout: 5)); app.alerts.buttons["清除摘要"].tap()
        let empty = app.staticTexts["还没有此级别的摘要"]; try reveal(empty, app: app)
        XCTAssertTrue(empty.exists); capture(app, "Actual log clear empty")
    }
    @MainActor func testSyntheticLogsPagingAndPreviewDarkMaximumType() throws {
        let app = application(core: true, fixture: true)
        app.launchEnvironment["VELUNE_UI_TEST_DARK"] = "1"
        app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
        app.launch(); try open(app)
        capture(app, "Log first viewport")
        let loaded = app.descendants(matching: .any)["log-loaded"].firstMatch
        try reveal(loaded, app: app); XCTAssertTrue(loaded.exists)
        let automatic = app.switches["log-auto"].firstMatch; try reveal(automatic, app: app); automatic.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)).tap()
        XCTAssertEqual(automatic.value as? String, "0")
        capture(app, "Synthetic log overview dark large")
        let more = app.buttons["log-more"]; try reveal(more, app: app); more.tap()
        let older = app.buttons["log-entry-24"]; try reveal(older, app: app); capture(app, "Synthetic log page dark large")
        older.tap(); XCTAssertTrue(app.navigationBars["事件摘要"].waitForExistence(timeout: 5)); capture(app, "Synthetic event detail dark large")
        app.navigationBars.buttons.element(boundBy: 0).tap()
        let preview = app.buttons["diagnostic-preview"]; try reveal(preview, app: app); preview.tap()
        XCTAssertTrue(app.navigationBars["诊断摘要预览"].waitForExistence(timeout: 5)); capture(app, "Synthetic diagnostic preview dark large")
        let save = app.buttons["diagnostic-save"]; try reveal(save, app: app); capture(app, "Synthetic diagnostic scope dark large")
        XCTAssertTrue(save.isEnabled)
    }
    @MainActor func testDisconnectedDiagnosticSystemCancellation() throws {
        let app = application(core: false, fixture: false); app.launch(); try open(app)
        let preview = app.buttons["diagnostic-preview"]; try reveal(preview, app: app); preview.tap()
        let save = app.buttons["diagnostic-save"]; try reveal(save, app: app); save.tap()
        let bar = app.navigationBars["FullDocumentManagerViewControllerNavigationBar"]
        XCTAssertTrue(bar.waitForExistence(timeout: 15)); bar.swipeDown()
        let notice = app.staticTexts["已取消保存。"]
        XCTAssertTrue(notice.waitForExistence(timeout: 10)); capture(app, "Disconnected diagnostic cancellation")
    }
    @MainActor func testLogReadFailureDoesNotShowSuccessfulEmptyState() throws {
        let app = application(core: true, fixture: true)
        app.launchEnvironment["VELUNE_UI_TEST_LOG_FAILURE"] = "1"
        app.launch(); try open(app)
        let error = app.staticTexts["log-error"]; try reveal(error, app: app)
        XCTAssertTrue(error.exists); XCTAssertFalse(app.staticTexts["还没有此级别的摘要"].exists)
        capture(app, "Synthetic log read failure")
        try failedPreview(app, retained: false)
    }
    @MainActor func testDiagnosticPreviewDisclosesFailedReadWithRetainedSnapshot() throws {
        let app = application(core: true, fixture: true)
        app.launchEnvironment["VELUNE_UI_TEST_LOG_FAILURE_AFTER_FIRST_READ"] = "1"
        app.launch(); try open(app)
        let error = app.staticTexts["log-error"]
        try reveal(error, app: app); XCTAssertTrue(error.exists)
        try failedPreview(app, retained: true)
    }
    @MainActor private func failedPreview(_ app: XCUIApplication, retained: Bool) throws {
        let preview = app.buttons["diagnostic-preview"]; try reveal(preview, app: app); preview.tap()
        let failure = app.staticTexts["diagnostic-read-failure"]; try reveal(failure, app: app)
        XCTAssertTrue(failure.label.contains(retained ? "保留上次成功读取的摘要" : "仅包含状态与版本"))
        capture(app, retained ? "Diagnostic failed read retained snapshot" : "Diagnostic failed read no snapshot")
        let loaded = app.descendants(matching: .any)["diagnostic-loaded"].firstMatch; try reveal(loaded, app: app)
        XCTAssertTrue(loaded.label.contains(retained ? "16" : "0"), loaded.debugDescription)
        if retained { XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "上次成功读取的快照")).firstMatch.exists) }
        capture(app, retained ? "Diagnostic failed read retained scope" : "Diagnostic failed read empty scope")
    }
    @MainActor private func application(core: Bool, fixture: Bool) -> XCUIApplication {
        let app = XCUIApplication(); app.launchEnvironment["VELUNE_UI_TEST_ROOT"] = UUID().uuidString
        if core { app.launchEnvironment["VELUNE_UI_TEST_NODES"] = "1" }
        if fixture { app.launchEnvironment["VELUNE_UI_TEST_LOG_FIXTURE"] = "1" }
        app.launchArguments = ["-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        return app
    }
    @MainActor private func open(_ app: XCUIApplication) throws {
        XCTAssertTrue(app.tabBars.buttons["设置"].waitForExistence(timeout: 15)); app.tabBars.buttons["设置"].tap()
        let entry = app.buttons["logs-link"]; try reveal(entry, app: app); entry.tap()
    }
    @MainActor private func reveal(_ element: XCUIElement, app: XCUIApplication) throws {
        for _ in 0..<35 { if element.exists && element.isHittable { return }; app.swipeUp() }
        if element.exists && element.isHittable { return }
        let tree = XCTAttachment(string: app.debugDescription); tree.lifetime = .keepAlways; add(tree)
        XCTFail("日志控件未出现：\(element.identifier)"); throw NSError(domain: "VeluneLogUITests", code: 1)
    }
    @MainActor private func capture(_ app: XCUIApplication, _ name: String) {
        let image = XCTAttachment(screenshot: app.screenshot()); image.name = name; image.lifetime = .keepAlways; add(image)
    }
}
