import XCTest

final class QRCodeImportJourneyTests: XCTestCase {
    private let address = "https://example.invalid/qr?token=synthetic%2Bimage"
    private let previous = "https://example.invalid/existing"
    @MainActor func testURLOnlyImportWithAutomaticName() throws {
        let app = application(); app.launch()
        XCTAssertTrue(app.buttons["overview-connect"].waitForExistence(timeout: 15))
        XCTAssertFalse(app.staticTexts["当前配置"].exists)
        capture(app, "Velune-empty-home")
        try openImport(app)
        let field = app.textFields["HTTPS 订阅地址"]
        field.tap(); field.typeText(address); done(app)
        XCTAssertFalse(app.switches["import-defer-resources"].exists)
        let submit = app.buttons["import-confirm"]
        XCTAssertTrue(submit.isEnabled)
        submit.tap()
        let row = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@ AND label CONTAINS %@", "profile-row-", "我的订阅")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 25))
        row.tap()
        XCTAssertTrue(app.buttons["revision-open"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["revision-submit"].exists)
        XCTAssertFalse(app.staticTexts["revision-source"].exists)
        XCTAssertFalse(app.switches["revision-force-update"].exists)
        XCTAssertFalse(app.buttons["subscription-link-navigation"].exists)
        capture(app, "Velune-profile-summary")
        let manage = app.buttons["管理与分享"]
        try reveal(manage, app: app); manage.tap()
        let linkButton = app.buttons["subscription-link-navigation"]
        try reveal(linkButton, app: app)
        XCTAssertTrue(linkButton.exists)
        app.tabBars.buttons["概览"].tap()
        let summary = app.descendants(matching: .any)["overview-profile-summary"]
        XCTAssertTrue(summary.waitForExistence(timeout: 10))
        XCTAssertTrue(summary.label.contains("我的订阅"))
        XCTAssertFalse(app.staticTexts["当前配置"].exists)
        XCTAssertFalse(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "当前内核")).firstMatch.exists)
        capture(app, "Velune-selected-home")
    }

    @MainActor func testDashboardImportShortcutsDarkLarge() throws {
        let app = application(darkLarge: true)
        // 本用例只检查导入入口，保留隔离资料库，不注入二维码测试说明和下载替身。
        app.launchEnvironment.removeValue(forKey: "VELUNE_UI_TEST_QR_IMPORT")
        app.launch()
        let file = app.buttons["start-file-import"]
        XCTAssertTrue(file.waitForExistence(timeout: 15))
        capture(app, "Velune-large-empty")
        try reveal(file, app: app)
        file.tap()
        XCTAssertTrue(app.navigationBars["导入配置"].waitForExistence(timeout: 10))
        try reveal(app.buttons["选择 YAML 文件"], app: app)
        XCTAssertTrue(app.segmentedControls["import-method"].buttons["文件"].isSelected)
        app.buttons["取消"].tap()
        let nodes = app.buttons["start-node-import"]
        try reveal(nodes, app: app)
        nodes.tap()
        XCTAssertTrue(app.navigationBars["导入配置"].waitForExistence(timeout: 10))
        try reveal(app.textViews["import-node-uris"], app: app)
        XCTAssertTrue(app.textViews["import-node-uris"].isHittable)
    }

    @MainActor func testProfileActionsRefreshAndSelect() throws {
        let app = application()
        app.launch()
        for index in 1...2 {
            try openImport(app)
            let field = app.textFields["HTTPS 订阅地址"]
            field.tap()
            field.typeText(address)
            done(app)
            app.buttons["import-confirm"].tap()
            let rows = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "profile-row-"))
            XCTAssertTrue(rows.element(boundBy: index - 1).waitForExistence(timeout: 25))
        }
        let choose = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "choose-profile-")).element(boundBy: 1)
        XCTAssertTrue(choose.isEnabled)
        choose.tap()
        expectation(for: NSPredicate(format: "label BEGINSWITH %@", "已选中"), evaluatedWith: choose)
        waitForExpectations(timeout: 8)
        capture(app, "Velune-subscriptions")
        let refresh = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "refresh-profile-")).firstMatch
        refresh.tap()
        let all = app.buttons["refresh-subscriptions"]
        XCTAssertTrue(all.waitForExistence(timeout: 10))
        expectation(for: NSPredicate(format: "enabled == true"), evaluatedWith: all)
        waitForExpectations(timeout: 10)
        all.tap()
        expectation(for: NSPredicate(format: "enabled == true"), evaluatedWith: all)
        waitForExpectations(timeout: 10)
        app.buttons["import-profile"].tap()
        try count(app, fetches: 5, profiles: 2)
    }

    @MainActor func testActualImagePickerPreviewExplicitImportAndReopen() throws {
        let app = application(); app.launch(); try openImport(app)
        capture(app, "QR-import-first-viewport-light")
        let filename = try exportFixture(app); try chooseImage(app, filename: filename)
        try count(app, fetches: 0, profiles: 0)
        try showPayload(app, theme: "light")
        try useButton(app).tap()
        let field = app.textFields["HTTPS 订阅地址"]; try reveal(field, app: app)
        XCTAssertEqual(field.value as? String, address)
        let name = app.textFields["import-name"]; try reveal(name, app: app); name.tap(); name.typeText("图片订阅"); done(app)
        try count(app, fetches: 0, profiles: 0)
        capture(app, "QR-import-applied-still-no-download-light")
        let submit = app.buttons["import-confirm"]; XCTAssertTrue(submit.isEnabled); submit.tap()
        let row = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@ AND label CONTAINS %@", "profile-row-", "图片订阅")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 20)); let identity = row.identifier
        row.tap()
        let manage = app.buttons["管理与分享"]; try reveal(manage, app: app); manage.tap()
        try reveal(app.buttons["subscription-link-navigation"], app: app); app.buttons["subscription-link-navigation"].tap()
        let revealLink = app.buttons["subscription-link-reveal"]; try reveal(revealLink, app: app); revealLink.tap()
        let saved = app.staticTexts["subscription-link-text"]; try reveal(saved, app: app)
        XCTAssertEqual(saved.label, address); capture(app, "QR-import-saved-keychain-address-light")
        app.terminate(); app.launch()
        XCTAssertTrue(app.tabBars.buttons["配置"].waitForExistence(timeout: 20)); app.tabBars.buttons["配置"].tap()
        XCTAssertTrue(app.buttons[identity].waitForExistence(timeout: 15)); capture(app, "QR-import-reopened-library-light")
        app.buttons["import-profile"].tap(); XCTAssertTrue(app.navigationBars["导入配置"].waitForExistence(timeout: 10)); try count(app, fetches: 0, profiles: 1)
        XCTAssertFalse(app.staticTexts["qr-import-count"].exists)
        capture(app, "QR-import-reopened-no-automatic-fetch-light")
    }
    @MainActor func testDarkMaximumTypeReplacementCancelConfirmAndPickerCancel() throws {
        let app = application(darkLarge: true); app.launch(); try openImport(app)
        capture(app, "QR-import-first-viewport-dark-large")
        let filename = try exportFixture(app)
        let field = app.textFields["HTTPS 订阅地址"]; try reveal(field, app: app); field.tap(); field.typeText(previous); done(app)
        try chooseImage(app, filename: filename); try showPayload(app, theme: "dark-large")
        try useButton(app).tap()
        let alert = app.alerts.firstMatch; XCTAssertTrue(alert.waitForExistence(timeout: 5))
        capture(app, "QR-import-replacement-confirmation-dark-large"); alert.buttons["取消"].tap()
        try reveal(field, app: app); XCTAssertEqual(field.value as? String, previous)
        try count(app, fetches: 0, profiles: 0)
        try useButton(app).tap(); XCTAssertTrue(alert.waitForExistence(timeout: 5)); alert.buttons["使用识别的地址"].tap()
        try reveal(field, app: app); XCTAssertEqual(field.value as? String, address)
        try count(app, fetches: 0, profiles: 0)
        capture(app, "QR-import-replacement-applied-no-download-dark-large")
        try reveal(app.buttons["qr-import-pick"], app: app); app.buttons["qr-import-pick"].tap()
        try cancelPicker(app); try reveal(field, app: app); XCTAssertEqual(field.value as? String, address)
        app.navigationBars["导入配置"].buttons["取消"].tap()
        app.buttons["import-profile"].tap(); try count(app, fetches: 0, profiles: 0)
        XCTAssertFalse(app.staticTexts["qr-import-count"].exists)
        capture(app, "QR-import-cancelled-no-profile-dark-large")
    }
    @MainActor func testBlankImageKeepsDraftAndLibrary() throws { try negative(kind: "blank", expected: "没有识别到二维码", identifier: "qr-import-error") }
    @MainActor func testUnsupportedQRDoesNotOpenOrImportItsContent() throws { try negative(kind: "unsupported", expected: "无法用作订阅地址", identifier: "qr-import-unsupported") }

    @MainActor private func negative(kind: String, expected: String, identifier: String) throws {
        let app = application(kind: kind); app.launch(); try openImport(app)
        let filename = try exportFixture(app)
        let field = app.textFields["HTTPS 订阅地址"]; try reveal(field, app: app); field.tap(); field.typeText(previous); done(app)
        try chooseImage(app, filename: filename, waitForResults: false)
        let message = app.staticTexts[identifier]; XCTAssertTrue(message.waitForExistence(timeout: 15)); try reveal(message, app: app)
        XCTAssertTrue(message.label.contains(expected)); capture(app, "QR-import-" + kind + "-recovery-light")
        XCTAssertEqual(app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "qr-import-use-")).count, 0)
        try reveal(field, app: app); XCTAssertEqual(field.value as? String, previous)
        try count(app, fetches: 0, profiles: 0)
    }
    @MainActor private func application(darkLarge: Bool = false, kind: String = "valid") -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["VELUNE_UI_TEST_ROOT"] = UUID().uuidString
        app.launchEnvironment["VELUNE_UI_TEST_QR_IMPORT"] = "1"
        app.launchEnvironment["VELUNE_UI_TEST_QR_KIND"] = kind
        app.launchArguments = ["-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        if darkLarge {
            app.launchEnvironment["VELUNE_UI_TEST_DARK"] = "1"
            app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
        }
        return app
    }
    @MainActor private func openImport(_ app: XCUIApplication) throws {
        XCTAssertTrue(app.tabBars.buttons["配置"].waitForExistence(timeout: 20)); app.tabBars.buttons["配置"].tap()
        XCTAssertTrue(app.buttons["import-profile"].waitForExistence(timeout: 15)); app.buttons["import-profile"].tap()
        XCTAssertTrue(app.navigationBars["导入配置"].waitForExistence(timeout: 10))
    }
    @MainActor private func exportFixture(_ app: XCUIApplication) throws -> String {
        let button = app.buttons["qr-test-export-fixture"]; try reveal(button, app: app); button.tap()
        let panel = app.navigationBars["FullDocumentManagerViewControllerNavigationBar"]; XCTAssertTrue(panel.waitForExistence(timeout: 15))
        capture(app, "QR-import-actual-system-PNG-save-" + (app.launchEnvironment["VELUNE_UI_TEST_QR_KIND"] ?? "valid") +
                (app.launchEnvironment["VELUNE_UI_TEST_DARK"] == "1" ? "-dark-large" : "-light"))
        let save = app.buttons.matching(NSPredicate(format: "label IN %@", ["保存", "Save"])).firstMatch
        XCTAssertTrue(save.isEnabled)
        var closed = false
        for _ in 0..<2 {
            if save.exists && save.isHittable { save.tap() }
            let expectation = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: panel)
            if XCTWaiter.wait(for: [expectation], timeout: 8) == .completed { closed = true; break }
        }
        XCTAssertTrue(closed, "系统保存面板未关闭")
        guard closed else { throw NSError(domain: "VeluneQRImportUITests", code: 2) }
        let notice = app.staticTexts["qr-test-fixture-notice"]
        XCTAssertTrue(notice.waitForExistence(timeout: 10)); try reveal(notice, app: app)
        XCTAssertTrue(notice.label.hasPrefix("合成图片已保存："))
        return notice.label.replacingOccurrences(of: "合成图片已保存：", with: "")
    }
    @MainActor private func chooseImage(_ app: XCUIApplication, filename: String, waitForResults: Bool = true) throws {
        let pick = app.buttons["qr-import-pick"]; try reveal(pick, app: app); pick.tap()
        XCTAssertTrue(app.navigationBars["FullDocumentManagerViewControllerNavigationBar"].waitForExistence(timeout: 15))
        let stem = (filename as NSString).deletingPathExtension
        let file = app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH %@", stem)).firstMatch
        XCTAssertTrue(file.waitForExistence(timeout: 15)); file.tap()
        if waitForResults {
            let count = app.staticTexts["qr-import-count"]; XCTAssertTrue(count.waitForExistence(timeout: 15)); try reveal(count, app: app)
            XCTAssertTrue(count.label.contains("1"))
        }
    }
    @MainActor private func showPayload(_ app: XCUIApplication, theme: String) throws {
        let disclosure = app.buttons["查看完整地址"]; try reveal(disclosure, app: app); disclosure.tap()
        let payload = app.staticTexts.matching(NSPredicate(format: "identifier BEGINSWITH %@", "qr-import-payload-")).firstMatch
        try reveal(payload, app: app); XCTAssertEqual(payload.label, address)
        capture(app, "QR-import-explicit-payload-" + theme)
    }
    @MainActor private func useButton(_ app: XCUIApplication) throws -> XCUIElement {
        let button = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "qr-import-use-")).firstMatch
        try reveal(button, app: app); return button
    }
    @MainActor private func count(_ app: XCUIApplication, fetches: Int, profiles: Int) throws {
        let fetch = app.staticTexts["qr-test-fetch-count"], library = app.staticTexts["qr-test-library-count"]
        try reveal(fetch, app: app); XCTAssertEqual(fetch.label, "合成订阅请求：\(fetches)")
        try reveal(library, app: app); XCTAssertEqual(library.label, "资料库配置：\(profiles)")
    }
    @MainActor private func done(_ app: XCUIApplication) {
        let done = app.buttons["import-keyboard-done"]; XCTAssertTrue(done.waitForExistence(timeout: 5)); done.tap()
    }
    @MainActor private func cancelPicker(_ app: XCUIApplication) throws {
        let panel = app.navigationBars["FullDocumentManagerViewControllerNavigationBar"]
        let start = app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: app.frame.midX, dy: panel.frame.minY - 10))
        start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: 400)), withVelocity: .slow, thenHoldForDuration: 0.2)
        if panel.exists {
            if panel.buttons["BackButton"].exists { panel.buttons["BackButton"].tap() }
            let cancel = panel.descendants(matching: .any).matching(NSPredicate(format: "label IN %@", ["取消", "Cancel"])).firstMatch
            XCTAssertTrue(cancel.waitForExistence(timeout: 5)); cancel.tap()
        }
        expectation(for: NSPredicate(format: "exists == false"), evaluatedWith: panel); waitForExpectations(timeout: 10)
    }
    @MainActor private func reveal(_ element: XCUIElement, app: XCUIApplication) throws {
        var upward = true
        for _ in 0..<24 {
            let importBar = app.navigationBars["导入配置"]
            let bar = importBar.exists ? importBar : app.navigationBars.firstMatch
            let top = bar.frame.maxY + 8
            let tabs = app.tabBars.firstMatch
            let bottom = min(app.frame.maxY - 50, tabs.exists && tabs.isHittable ? tabs.frame.minY - 8 : app.frame.maxY - 50)
            var shift: CGFloat = upward ? -320 : 320
            if element.exists, element.frame.width > 1, element.frame.height > 1 {
                let frame = element.frame
                if element.isHittable, frame.minY >= top, frame.maxY <= bottom { return }
                let delta = frame.minY < top ? top - frame.minY : min(0, bottom - frame.maxY)
                if abs(delta) >= 1 {
                    upward = delta < 0
                    shift = delta > 0 ? max(64, min(250, delta)) : min(-64, max(-250, delta))
                }
            } else {
                // 使用当前模态表单的滚动条判断边界，避免在列表底部反复向下搜索上方控件。
                let indicators = app.otherElements.matching(NSPredicate(format: "label CONTAINS[c] %@ OR label CONTAINS %@", "Vertical scroll bar", "垂直滚动条")).allElementsBoundByIndex
                if let value = indicators.last?.value as? String,
                   let percentage = Double(value.replacingOccurrences(of: "%", with: "")) {
                    if percentage >= 99 { upward = false }
                    else if percentage <= 1 { upward = true }
                    shift = upward ? -320 : 320
                }
            }
            let start = app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: app.frame.midX, dy: (top + bottom) / 2))
            start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: shift)), withVelocity: .slow, thenHoldForDuration: 0.2)
        }
        let tree = XCTAttachment(string: app.debugDescription); tree.name = "QR import missing native control"; tree.lifetime = .keepAlways; add(tree)
        XCTFail("二维码导入控件未完整显示"); throw NSError(domain: "VeluneQRImportUITests", code: 1)
    }
    @MainActor private func capture(_ app: XCUIApplication, _ name: String) {
        let item = XCTAttachment(screenshot: app.screenshot()); item.name = name; item.lifetime = .keepAlways; add(item)
    }
}
