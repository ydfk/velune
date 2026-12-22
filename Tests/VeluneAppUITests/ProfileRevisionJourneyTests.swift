import XCTest

final class ProfileRevisionJourneyTests: XCTestCase {
    @MainActor func testLocalStrictFailureThenExplicitSavePersistsAndNeedsResources() throws {
        let app = application(); app.launch(); try open(app)
        let editor = app.textViews["revision-yaml"]; try reveal(editor, app: app)
        try replace(editor, in: app, text: configuration + "\n# synthetic local saved\n")
        dismissKeyboard(app)
        let submit = app.buttons["revision-submit"]; try reveal(submit, app: app); submit.tap()
        let failure = app.staticTexts["revision-error"]; try reveal(failure, app: app)
        XCTAssertTrue(failure.label.contains("未完成")); capture(app, "Revision strict local failure preserves draft")
        try enableDeferral(app); try reveal(submit, app: app); submit.tap()
        try expectNotice(app, contains: "原文已保存"); capture(app, "Revision explicit local source saved")
        app.terminate(); app.launch(); try open(app); try reveal(app.textViews["revision-yaml"], app: app)
        XCTAssertTrue((app.textViews["revision-yaml"].value as? String)?.contains("synthetic local saved") == true)
        let resources = app.buttons["profile-resources-link"]; try reveal(resources, app: app); resources.tap()
        let local = app.buttons["local-resource-link"]; try reveal(local, app: app); local.tap()
        let missing = app.descendants(matching: .any)["local-resource-missing"].firstMatch; try reveal(missing, app: app)
        XCTAssertTrue(missing.label.contains("2") || (missing.value as? String)?.contains("2") == true)
        capture(app, "Revision saved source still requires local inputs")
    }
    @MainActor func testSubscriptionStrictFailureThenDeferredUpdateAndConditionalNoChange() throws {
        let app = application(remote: true); app.launch(); try open(app)
        let submit = app.buttons["revision-submit"]; try reveal(submit, app: app); submit.tap()
        try reveal(app.staticTexts["revision-error"], app: app)
        XCTAssertTrue(app.staticTexts["revision-error"].label.contains("未完成"))
        try enableDeferral(app); try reveal(submit, app: app); submit.tap()
        try expectNotice(app, contains: "原文已保存"); capture(app, "Revision explicit subscription saved")
        let source = app.staticTexts["revision-source"]; try reveal(source, app: app, needsHit: false)
        XCTAssertTrue(source.label.contains("synthetic subscription revision"))
        try reveal(submit, app: app); submit.tap(); try expectNotice(app, contains: "原文版本未变")
        capture(app, "Revision conditional response preparation unchanged")
        app.terminate(); app.launch(); try open(app)
        try reveal(app.staticTexts["revision-source"], app: app, needsHit: false)
        XCTAssertTrue(app.staticTexts["revision-source"].label.contains("synthetic subscription revision"))
    }
    @MainActor func testCancelSubscriptionResponseAndRereadBeforeRetry() throws {
        let app = application(remote: true); app.launchEnvironment["VELUNE_UI_TEST_REVISION_DELAY"] = "1"
        app.launch(); try open(app); try enableDeferral(app)
        let submit = app.buttons["revision-submit"]; try reveal(submit, app: app); submit.tap()
        let cancel = app.buttons["revision-cancel"]; try reveal(cancel, app: app); cancel.tap()
        let failure = app.staticTexts["revision-error"]; try reveal(failure, app: app)
        expectation(for: NSPredicate(format: "label CONTAINS %@", "操作已取消"), evaluatedWith: failure)
        waitForExpectations(timeout: 10); XCTAssertFalse(submit.isEnabled); capture(app, "Revision cancellation requires reread")
        let reload = app.buttons["revision-reload"]; try reveal(reload, app: app); reload.tap()
        try reveal(submit, app: app); XCTAssertTrue(submit.isEnabled); submit.tap()
        try expectNotice(app, contains: "原文已保存", timeout: 15)
        capture(app, "Revision cancelled subscription retry saved")
    }
    @MainActor func testSourceConflictPreservesDraftAndRereadRequiresConfirmation() throws {
        let app = application(); app.launch(); try open(app)
        let editor = app.textViews["revision-yaml"]; try reveal(editor, app: app)
        try replace(editor, in: app, text: configuration + "\n# unsaved local draft\n"); dismissKeyboard(app)
        let change = app.buttons["revision-fixture-source-change"]; try reveal(change, app: app); change.tap()
        let failure = app.staticTexts["revision-error"]; try reveal(failure, app: app)
        XCTAssertTrue(failure.label.contains("源版本")); XCTAssertFalse(app.buttons["revision-submit"].isEnabled)
        capture(app, "Revision external source conflict retains draft")
        let reload = app.buttons["revision-reload"]; try reveal(reload, app: app); reload.tap()
        let alert = app.alerts.firstMatch; XCTAssertTrue(alert.waitForExistence(timeout: 5)); capture(app, "Revision discard draft confirmation")
        alert.buttons["取消"].tap(); try reveal(editor, app: app)
        XCTAssertTrue((editor.value as? String)?.contains("unsaved local draft") == true)
        try reveal(reload, app: app); reload.tap(); alert.buttons["重新读取"].tap()
        try reveal(editor, app: app)
        expectation(for: NSPredicate(format: "value CONTAINS %@", "synthetic other local edit"), evaluatedWith: editor)
        waitForExpectations(timeout: 10)
        XCTAssertFalse((editor.value as? String)?.contains("unsaved local draft") == true)
    }
    @MainActor func testDarkMaximumTypeSubscriptionOptionsAndSavedResult() throws {
        let app = application(remote: true)
        app.launchEnvironment["VELUNE_UI_TEST_DARK"] = "1"
        app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
        app.launch(); try open(app); capture(app, "Revision dark large first viewport")
        try enableDeferral(app); capture(app, "Revision dark large explicit preparation option")
        let submit = app.buttons["revision-submit"]; try reveal(submit, app: app); submit.tap()
        try expectNotice(app, contains: "原文已保存"); capture(app, "Revision dark large saved result")
        let force = app.switches["revision-force-update"]; try reveal(force, app: app)
        XCTAssertEqual(force.value as? String, "0")
    }
    @MainActor func testMaximumTypeLocalKeyboardHasOneReachableCompletionAction() throws {
        let app = application()
        app.launchEnvironment["VELUNE_UI_TEST_DARK"] = "1"
        app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
        app.launch(); try open(app)
        let editor = app.textViews["revision-yaml"]; try reveal(editor, app: app, needsHit: false)
        let top = max(editor.frame.minY, app.navigationBars.firstMatch.frame.maxY + 12)
        let bottom = min(editor.frame.maxY, app.tabBars.firstMatch.frame.minY - 12)
        XCTAssertGreaterThan(bottom, top)
        app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: editor.frame.midX, dy: (top + bottom) / 2)).tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
        dismissKeyboard(app)
        capture(app, "Revision maximum type keyboard dismissed")
    }
    @MainActor private func application(remote: Bool = false) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["VELUNE_UI_TEST_ROOT"] = UUID().uuidString
        app.launchEnvironment["VELUNE_UI_TEST_REVISION"] = "1"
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
    @MainActor private func enableDeferral(_ app: XCUIApplication) throws {
        let toggle = app.switches["revision-defer-resources"]; try reveal(toggle, app: app)
        XCTAssertEqual(toggle.value as? String, "0")
        let thumb = toggle.switches.firstMatch
        if thumb.exists { thumb.tap() } else { toggle.tap() }
        expectation(for: NSPredicate(format: "value == %@", "1"), evaluatedWith: toggle); waitForExpectations(timeout: 5)
    }
    @MainActor private func replace(_ editor: XCUIElement, in app: XCUIApplication, text: String) throws {
        editor.tap(); editor.press(forDuration: 1.2)
        let select = app.descendants(matching: .any).matching(NSPredicate(format: "label IN %@", ["全选", "Select All"])).firstMatch
        XCTAssertTrue(select.waitForExistence(timeout: 5)); select.tap(); editor.typeText(text)
    }
    @MainActor private func dismissKeyboard(_ app: XCUIApplication) {
        if app.keyboards.firstMatch.exists {
            let done = app.buttons["revision-keyboard-done"]
            XCTAssertTrue(done.waitForExistence(timeout: 5))
            XCTAssertEqual(app.buttons.matching(identifier: "revision-keyboard-done").count, 1)
            XCTAssertTrue(done.isHittable)
            capture(app, "Revision local single keyboard completion")
            done.tap()
            expectation(for: NSPredicate(format: "exists == false"), evaluatedWith: app.keyboards.firstMatch)
            waitForExpectations(timeout: 5)
        }
    }
    @MainActor private func expectNotice(_ app: XCUIApplication, contains text: String, timeout: TimeInterval = 15) throws {
        let value = app.staticTexts["revision-notice"]; try reveal(value, app: app, needsHit: false)
        expectation(for: NSPredicate(format: "label CONTAINS %@", text), evaluatedWith: value)
        waitForExpectations(timeout: timeout)
    }
    @MainActor private func reveal(_ value: XCUIElement, app: XCUIApplication, needsHit: Bool = true) throws {
        for up in [true, false] {
            for _ in 0..<14 {
                let top = app.navigationBars.firstMatch.frame.maxY + 8
                let bottom = min(app.tabBars.firstMatch.frame.minY - 8, app.frame.maxY - 50)
                if value.exists, value.frame.minY >= top, value.frame.maxY <= bottom, (!needsHit || value.isHittable) { return }
                if value.exists, !needsHit, value.frame.intersects(CGRect(x: 0, y: top, width: app.frame.width, height: bottom - top)) { return }
                let movingUp = value.exists ? value.frame.midY > (top + bottom) / 2 : up
                // 右侧表单留白起手，避免手势被长原文的 TextEditor 接管。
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
    private let configuration = """
    mode: rule
    proxy-providers:
      nodes: {type: file, path: local/nodes.yaml}
    proxy-groups:
      - {name: Choice, type: select, use: [nodes]}
    rule-providers:
      domains: {type: file, path: local/rules.yaml, behavior: domain}
    rules: ["RULE-SET,domains,Choice", "MATCH,DIRECT"]
    dns: {enable: true, enhanced-mode: redir-host, nameserver: [127.0.0.1]}
    """
}
