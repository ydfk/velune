import XCTest

final class ConfigurationIssueJourneyTests: XCTestCase {
    @MainActor func testLocateCorrectAndPersistRejectedLocalSource() throws { try localJourney(darkLarge: false) }
    @MainActor func testDarkMaximumTypeLocateCorrectAndSave() throws { try localJourney(darkLarge: true) }
    @MainActor func testDownloadedCandidateNeverLocatesOldDisplayedSource() throws {
        let app = application(remote: true); app.launchEnvironment["VELUNE_UI_TEST_REVISION_INVALID"] = "1"
        app.launch(); try open(app)
        let submit = app.buttons["revision-submit"]; try reveal(submit, app: app); submit.tap()
        let failure = app.staticTexts["revision-error"]; try reveal(failure, app: app, needsHit: false)
        XCTAssertTrue(failure.label.hasPrefix("下载的新原文"))
        XCTAssertTrue(failure.label.contains("第 3 行"))
        XCTAssertFalse(failure.label.contains("Missing-candidate"))
        XCTAssertFalse(app.buttons["revision-locate"].exists)
        capture(app, "Downloaded candidate diagnostic preserves old source")
        let source = app.staticTexts["revision-source"]; try reveal(source, app: app, needsHit: false)
        XCTAssertTrue(source.label.contains("proxy-providers:")); XCTAssertFalse(source.label.contains("Missing-candidate"))
        app.terminate(); app.launch(); try open(app)
        try reveal(app.staticTexts["revision-source"], app: app, needsHit: false)
        XCTAssertFalse(app.staticTexts["revision-source"].label.contains("Missing-candidate"))
    }
    @MainActor func testUnlocatedCoreRejectionHasNoInventedLineAndPreservesOriginal() throws {
        let app = application(); app.launch(); try open(app)
        let editor = app.textViews["revision-yaml"]; try reveal(editor, app: app)
        try replace(editor, in: app, text: "mode: rule\nproxies:\n  - {name: A, type: not-supported, password: private-marker}\nrules: ['MATCH,DIRECT']\n")
        try dismissKeyboard(app)
        let submit = app.buttons["revision-submit"]; try reveal(submit, app: app); submit.tap()
        let failure = app.staticTexts["revision-error"]; try reveal(failure, app: app, needsHit: false)
        XCTAssertTrue(failure.label.contains("未获得可确认的位置"))
        XCTAssertFalse(failure.label.contains("private-marker")); XCTAssertFalse(failure.label.contains("第 1 行"))
        XCTAssertFalse(app.buttons["revision-locate"].exists); capture(app, "Unlocated core failure never invents source position")
        app.terminate(); app.launch(); try open(app); try reveal(app.textViews["revision-yaml"], app: app)
        XCTAssertFalse((app.textViews["revision-yaml"].value as? String)?.contains("private-marker") == true)
    }
    @MainActor private func localJourney(darkLarge: Bool) throws {
        let app = application()
        if darkLarge {
            app.launchEnvironment["VELUNE_UI_TEST_DARK"] = "1"
            app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
        }
        app.launch(); try open(app)
        let editor = app.textViews["revision-yaml"]; try reveal(editor, app: app)
        try replace(editor, in: app, text: "mode: rule\nrules:\n  - MATCH,Missing-private\n# corrected source candidate\n")
        try dismissKeyboard(app)
        let submit = app.buttons["revision-submit"]; try reveal(submit, app: app); submit.tap()
        let failure = app.staticTexts["revision-error"]; try reveal(failure, app: app, needsHit: false)
        XCTAssertTrue(failure.label.contains("第 3 行")); XCTAssertFalse(failure.label.contains("Missing-private"))
        capture(app, darkLarge ? "Local diagnostic dark large explanation" : "Local source diagnostic and exact source line")
        let locate = app.buttons["revision-locate"]; try reveal(locate, app: app); locate.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
        capture(app, darkLarge ? "Native selected source line dark large" : "Native selected source line")
        // 不再点击编辑器：输入应替换刚定位的整行，而不是追加到末尾。
        editor.typeText("  - MATCH,DIRECT")
        XCTAssertEqual(editor.value as? String, "mode: rule\nrules:\n  - MATCH,DIRECT\n# corrected source candidate\n")
        try dismissKeyboard(app)
        XCTAssertFalse(app.buttons["revision-locate"].exists)
        try reveal(submit, app: app); XCTAssertTrue(submit.isEnabled); submit.tap()
        let notice = app.staticTexts["revision-notice"]; try reveal(notice, app: app, needsHit: false)
        expectation(for: NSPredicate(format: "label CONTAINS %@", "原文已检查并保存"), evaluatedWith: notice)
        waitForExpectations(timeout: 15)
        capture(app, darkLarge ? "Located correction saved dark large" : "Located correction saved")
        app.terminate(); app.launch(); try open(app); try reveal(app.textViews["revision-yaml"], app: app)
        let value = app.textViews["revision-yaml"].value as? String ?? ""
        XCTAssertTrue(value.contains("corrected source candidate")); XCTAssertFalse(value.contains("Missing-private"))
    }
    @MainActor private func application(remote: Bool = false) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["VELUNE_UI_TEST_ROOT"] = UUID().uuidString
        app.launchEnvironment["VELUNE_UI_TEST_REVISION"] = "1"
        app.launchEnvironment["VELUNE_UI_TEST_REVISION_SIMPLE"] = "1"
        if remote { app.launchEnvironment["VELUNE_UI_TEST_REVISION_REMOTE"] = "1" }
        app.launchArguments = ["-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        return app
    }
    @MainActor private func open(_ app: XCUIApplication) throws {
        XCTAssertTrue(app.tabBars.buttons["配置"].waitForExistence(timeout: 20)); app.tabBars.buttons["配置"].tap()
        let row = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "profile-row-")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 15)); row.tap()
        let openSource = app.buttons["revision-open"]
        try reveal(openSource, app: app)
        XCTAssertFalse(app.textViews["revision-yaml"].exists)
        XCTAssertFalse(app.staticTexts["revision-source"].exists)
        openSource.tap()
        let options = app.buttons["高级选项"]
        try reveal(options, app: app)
        options.tap()
        try reveal(app.buttons["revision-reload"], app: app)
    }
    @MainActor private func replace(_ editor: XCUIElement, in app: XCUIApplication, text: String) throws {
        editor.tap()
        let select = app.buttons["revision-select-all"]
        XCTAssertTrue(select.waitForExistence(timeout: 5)); select.tap(); editor.typeText(text)
        XCTAssertEqual(editor.value as? String, text)
    }
    @MainActor private func dismissKeyboard(_ app: XCUIApplication) throws {
        if app.keyboards.firstMatch.exists {
            let done = app.buttons["revision-keyboard-done"]; XCTAssertTrue(done.waitForExistence(timeout: 5))
            XCTAssertEqual(app.buttons.matching(identifier: "revision-keyboard-done").count, 1)
            XCTAssertTrue(done.isHittable); done.tap()
            expectation(for: NSPredicate(format: "exists == false"), evaluatedWith: app.keyboards.firstMatch); waitForExpectations(timeout: 5)
        }
    }
    @MainActor private func reveal(_ value: XCUIElement, app: XCUIApplication, needsHit: Bool = true) throws {
        for up in [true, false] {
            for _ in 0..<14 {
                let top = app.navigationBars.firstMatch.frame.maxY + 8
                let bottom = min(app.tabBars.firstMatch.frame.minY - 8, app.frame.maxY - 50)
                if value.exists, value.frame.minY >= top, value.frame.maxY <= bottom, (!needsHit || value.isHittable) { return }
                if value.exists, !needsHit, value.frame.intersects(CGRect(x: 0, y: top, width: app.frame.width, height: bottom - top)) { return }
                let movingUp = value.exists ? value.frame.midY > (top + bottom) / 2 : up
                let start = app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: app.frame.width * 0.95, dy: movingUp ? bottom - 50 : top + 50))
                let end = app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: app.frame.width * 0.95, dy: movingUp ? top + 50 : bottom - 50))
                start.press(forDuration: 0.05, thenDragTo: end)
            }
        }
        XCTFail("未能在安全范围中找到控件：\(value.identifier)")
    }
    @MainActor private func capture(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot()); attachment.name = name; attachment.lifetime = .keepAlways; add(attachment)
    }
}
