import XCTest

final class NodeURIImportJourneyTests: XCTestCase {
    private enum Direction { case above, below }
    private let qrText = "trojan://synthetic%2Bnode@example.invalid:443?allowInsecure=1#QR%20Node"

    @MainActor func testTextMixedProtocolsPreviewImportAndReopenPreservesSelection() throws {
        let app = application(); app.launch(); try openImport(app)
        try textMode(app, kind: "YAML 配置")
        try type("保留配置", into: app.textFields["import-name"], app: app, direction: .above)
        try type("mode: rule\nrules: ['MATCH,DIRECT']\n", into: app.textViews["import-yaml"], app: app)
        app.buttons["import-confirm"].tap()
        let anchor = row("保留配置", app: app); XCTAssertTrue(anchor.waitForExistence(timeout: 20))
        let anchorID = anchor.identifier; XCTAssertTrue(anchor.label.contains("已选中"))
        app.buttons["import-profile"].tap(); try textMode(app, kind: "节点链接")
        try type("节点合成配置", into: app.textFields["import-name"], app: app, direction: .above)
        try type(mixedInput(), into: app.textViews["import-node-uris"], app: app)
        XCTAssertFalse(app.buttons["import-confirm"].isEnabled)
        capture(app, "Node-URI-input-light")
        try preview(app, count: 8); XCTAssertFalse(app.staticTexts["node-uri-yaml"].exists)
        try counters(app, profiles: 1)
        capture(app, "Node-URI-checked-no-import-light")
        let disclosure = app.buttons["查看生成的完整 YAML"]; try reveal(disclosure, app: app, direction: .above); disclosure.tap()
        let text = app.staticTexts["node-uri-yaml"]; try reveal(text, app: app, fully: false)
        let yaml = text.label
        for kind in ["ss", "vless", "trojan", "vmess", "hysteria2", "tuic", "anytls"] { XCTAssertTrue(yaml.contains("type: " + kind)) }
        capture(app, "Node-URI-YAML-first-portion-light")
        app.buttons["import-confirm"].tap()
        let saved = row("节点合成配置", app: app); XCTAssertTrue(saved.waitForExistence(timeout: 20))
        let identity = saved.identifier
        XCTAssertTrue(saved.label.contains("本地")); XCTAssertFalse(saved.label.contains("已选中"))
        XCTAssertTrue(app.buttons[anchorID].label.contains("已选中")); capture(app, "Node-URI-imported-selection-preserved-light")
        saved.tap()
        let initialOpen = app.buttons["revision-open"]
        XCTAssertTrue(initialOpen.waitForExistence(timeout: 10))
        XCTAssertFalse(app.textViews["revision-yaml"].exists)
        initialOpen.tap()
        try reveal(app.textViews["revision-yaml"], app: app)
        XCTAssertEqual(app.textViews["revision-yaml"].value as? String, yaml)
        XCTAssertFalse(app.buttons["subscription-link-navigation"].exists)
        capture(app, "Node-URI-saved-YAML-light")
        app.terminate(); app.launch()
        XCTAssertTrue(app.tabBars.buttons["配置"].waitForExistence(timeout: 20)); app.tabBars.buttons["配置"].tap()
        XCTAssertTrue(app.buttons[identity].waitForExistence(timeout: 15)); XCTAssertTrue(app.buttons[anchorID].label.contains("已选中"))
        app.buttons[identity].tap()
        let reopen = app.buttons["revision-open"]
        XCTAssertTrue(reopen.waitForExistence(timeout: 10))
        XCTAssertFalse(app.textViews["revision-yaml"].exists)
        reopen.tap()
        try reveal(app.textViews["revision-yaml"], app: app)
        XCTAssertEqual(app.textViews["revision-yaml"].value as? String, yaml)
        capture(app, "Node-URI-reopened-YAML-light")
    }

    @MainActor func testDarkMaximumTypeQRReplaceBackgroundAndEditInvalidation() throws {
        let app = application(darkLarge: true, kind: "nodes"); app.launch(); try openImport(app); try textMode(app, kind: "节点链接")
        try type("trojan://previous@example.invalid:443#Previous", into: app.textViews["import-node-uris"], app: app)
        capture(app, "Node-URI-input-dark-large")
        let filename = try exportFixture(app); try chooseImage(app, filename: filename)
        let disclosure = app.buttons["查看完整节点链接"]; try reveal(disclosure, app: app); disclosure.tap()
        let payload = app.staticTexts.matching(NSPredicate(format: "identifier BEGINSWITH %@", "qr-import-payload-")).firstMatch
        try reveal(payload, app: app); XCTAssertEqual(payload.label, qrText); capture(app, "Node-URI-QR-candidate-dark-large")
        let use = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "qr-import-use-nodes-")).firstMatch
        try reveal(use, app: app); use.tap()
        let alert = app.alerts.firstMatch; XCTAssertTrue(alert.waitForExistence(timeout: 5))
        capture(app, "Node-URI-QR-replacement-alert-dark-large"); alert.buttons["取消"].tap()
        let editor = app.textViews["import-node-uris"]; try reveal(editor, app: app, direction: .above)
        XCTAssertEqual(editor.value as? String, "trojan://previous@example.invalid:443#Previous")
        try reveal(use, app: app); use.tap(); XCTAssertTrue(alert.waitForExistence(timeout: 5)); alert.buttons["使用识别的节点链接"].tap()
        try reveal(editor, app: app, direction: .above); XCTAssertEqual(editor.value as? String, qrText)
        XCTAssertFalse(app.staticTexts["node-uri-count"].exists); XCTAssertFalse(app.buttons["import-confirm"].isEnabled)
        try preview(app, count: 1)
        let warning = app.staticTexts["node-uri-insecure-count"]; try reveal(warning, app: app)
        XCTAssertTrue(warning.label.contains("1")); capture(app, "Node-URI-certificate-option-dark-large")
        try counters(app, profiles: 0)
        XCUIDevice.shared.press(.home); app.activate()
        XCTAssertTrue(app.navigationBars["导入配置"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.staticTexts["node-uri-count"].exists)
        try reveal(editor, app: app, direction: .above); XCTAssertEqual(editor.value as? String, qrText)
        try preview(app, count: 1); try reveal(editor, app: app, direction: .above); editor.tap(); editor.typeText("x"); done(app)
        XCTAssertNotEqual(editor.value as? String, qrText); XCTAssertFalse(app.staticTexts["node-uri-count"].exists)
        XCTAssertFalse(app.buttons["import-confirm"].isEnabled); capture(app, "Node-URI-edit-invalidates-preview-dark-large")
        try counters(app, profiles: 0)
        app.navigationBars["导入配置"].buttons["取消"].tap(); try openImportFromList(app); try textMode(app, kind: "节点链接")
        try reveal(app.textViews["import-node-uris"], app: app)
        XCTAssertEqual(app.textViews["import-node-uris"].value as? String, "")
        XCTAssertFalse(app.staticTexts["node-uri-count"].exists); capture(app, "Node-URI-cancel-reopen-empty-dark-large")
    }

    @MainActor func testProductionControlsAtDarkMaximumTypeWithoutFixtureBanner() throws {
        let app = application(darkLarge: true, fixtures: false); app.launch(); try openImport(app)
        capture(app, "Node-URI-production-controls-initial-dark-large")
        try textMode(app, kind: "节点链接")
        try type(qrText, into: app.textViews["import-node-uris"], app: app)
        XCTAssertFalse(app.buttons["node-uri-test-fill-large"].exists)
        XCTAssertFalse(app.staticTexts["qr-test-fetch-count"].exists)
        try preview(app, count: 1)
        let warning = app.staticTexts["node-uri-insecure-count"]; try reveal(warning, app: app)
        capture(app, "Node-URI-production-controls-preview-dark-large")
        XCTAssertFalse(app.staticTexts["node-uri-yaml"].exists)
        app.navigationBars["导入配置"].buttons["取消"].tap()
        XCTAssertEqual(app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "profile-row-")).count, 0)
    }

    @MainActor func testInvalidMixedInputAndUnknownQRKeepSeparateYAMLDraft() throws {
        let app = application(kind: "unsupported"); app.launch(); try openImport(app); try textMode(app, kind: "YAML 配置")
        let yaml = "mode: direct\nrules: []\n"
        try type(yaml, into: app.textViews["import-yaml"], app: app)
        try textKind(app, "节点链接", direction: .above)
        let invalid = "ss://aes-128-gcm:synthetic@example.invalid:443\nvless://b76da8b5-2c12-44c9-b3b3-73df285fd889@example.invalid:443?type=ws&ed=bad"
        try type(invalid, into: app.textViews["import-node-uris"], app: app)
        let button = app.buttons["node-uri-preview"]; try reveal(button, app: app); button.tap()
        let error = app.staticTexts["node-uri-error"]; XCTAssertTrue(error.waitForExistence(timeout: 15)); try reveal(error, app: app)
        XCTAssertTrue(error.label.contains("第 2 条输入行")); XCTAssertFalse(app.staticTexts["node-uri-count"].exists)
        XCTAssertFalse(app.buttons["import-confirm"].isEnabled); capture(app, "Node-URI-atomic-error-light")
        let filename = try exportFixture(app); try chooseImage(app, filename: filename)
        let unsupported = app.staticTexts["qr-import-unsupported"]; XCTAssertTrue(unsupported.waitForExistence(timeout: 15))
        try reveal(unsupported, app: app); capture(app, "Node-URI-unknown-QR-recovery-light")
        XCTAssertFalse(app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "qr-import-use-nodes-")).firstMatch.exists)
        let editor = app.textViews["import-node-uris"]; try reveal(editor, app: app, direction: .above); XCTAssertEqual(editor.value as? String, invalid)
        try counters(app, profiles: 0)
        try textKind(app, "YAML 配置", direction: .above); try reveal(app.textViews["import-yaml"], app: app)
        XCTAssertEqual(app.textViews["import-yaml"].value as? String, yaml); capture(app, "Node-URI-YAML-draft-preserved-light")
    }

    @MainActor func testNodeAndGeneratedYAMLPagesAreBoundedAndResetOnPreview() throws {
        let app = application(); app.launch(); try openImport(app); try textMode(app, kind: "节点链接")
        let fill = app.buttons["node-uri-test-fill-large"]; try reveal(fill, app: app); fill.tap()
        XCTAssertFalse(app.staticTexts["node-uri-count"].exists)
        try preview(app, count: 32, direction: .above)
        let page = app.staticTexts["node-uri-page"]; try reveal(page, app: app)
        XCTAssertTrue(page.label.contains("1–20")); app.buttons["下一页节点"].tap()
        XCTAssertTrue(page.label.contains("21–32")); capture(app, "Node-URI-node-page2-light")
        let disclosure = app.buttons["查看生成的完整 YAML"]; try reveal(disclosure, app: app); disclosure.tap()
        let text = app.staticTexts["node-uri-yaml"]; try reveal(text, app: app, fully: false)
        let first = text.label
        XCTAssertEqual(first.utf8.count, 8192); XCTAssertTrue(first.contains("mode: rule"))
        capture(app, "Node-URI-bounded-YAML-page1-start-light")
        let next = app.buttons["下一段"]; try reveal(next, app: app); XCTAssertTrue(next.isEnabled); next.tap()
        XCTAssertTrue(text.waitForExistence(timeout: 10)); XCTAssertNotEqual(text.label, first); XCTAssertLessThanOrEqual(text.label.utf8.count, 8192)
        capture(app, "Node-URI-bounded-YAML-page2-controls-light")
        let previous = app.buttons["上一段"]; try reveal(previous, app: app); previous.tap(); XCTAssertEqual(text.label, first)
        try reveal(disclosure, app: app, direction: .above); disclosure.tap()
        try preview(app, count: 32, direction: .above); try reveal(page, app: app)
        XCTAssertTrue(page.label.contains("1–20")); try counters(app, profiles: 0)
        capture(app, "Node-URI-preview-resets-node-page-light")
    }

    @MainActor private func application(darkLarge: Bool = false, kind: String = "valid", fixtures: Bool = true) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["VELUNE_UI_TEST_ROOT"] = UUID().uuidString
        if fixtures { app.launchEnvironment["VELUNE_UI_TEST_QR_IMPORT"] = "1"; app.launchEnvironment["VELUNE_UI_TEST_NODE_URI"] = "1" }
        app.launchEnvironment["VELUNE_UI_TEST_QR_KIND"] = kind
        app.launchArguments = ["-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        if darkLarge {
            app.launchEnvironment["VELUNE_UI_TEST_DARK"] = "1"
            app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
        }
        return app
    }
    private func mixedInput() throws -> String {
        let uuid = "b76da8b5-2c12-44c9-b3b3-73df285fd889"
        let json = try JSONSerialization.data(withJSONObject: ["v": "2", "ps": "JSON", "add": "example.invalid", "port": 443, "id": uuid, "aid": 0, "net": "tcp"])
        return [
            "ss://aes-128-gcm:synthetic@example.invalid:443#SS",
            "vless://" + uuid + "@example.invalid:443#VLESS",
            "trojan://synthetic@example.invalid:443?allowInsecure=1#Trojan",
            "vmess://" + uuid + "@example.invalid:443#AEAD",
            "vmess://" + json.base64EncodedString(),
            "hy2://synthetic%2Bnode@example.invalid:443#Hy2",
            "tuic://" + uuid + ":synthetic@example.invalid:443#TUIC",
            "anytls://synthetic@example.invalid:443#AnyTLS"
        ].joined(separator: "\n")
    }
    @MainActor private func openImport(_ app: XCUIApplication) throws {
        XCTAssertTrue(app.tabBars.buttons["配置"].waitForExistence(timeout: 20)); app.tabBars.buttons["配置"].tap()
        try openImportFromList(app)
    }
    @MainActor private func openImportFromList(_ app: XCUIApplication) throws {
        XCTAssertTrue(app.buttons["import-profile"].waitForExistence(timeout: 15)); app.buttons["import-profile"].tap()
        XCTAssertTrue(app.navigationBars["导入配置"].waitForExistence(timeout: 10))
    }
    @MainActor private func textMode(_ app: XCUIApplication, kind: String) throws {
        let text = app.segmentedControls["import-method"].buttons["文本"]; try reveal(text, app: app); text.tap()
        try textKind(app, kind)
    }
    @MainActor private func textKind(_ app: XCUIApplication, _ kind: String, direction: Direction = .below) throws {
        let picker = app.buttons["import-text-kind"]; try reveal(picker, app: app, direction: direction); picker.tap()
        let option = app.buttons[kind]; XCTAssertTrue(option.waitForExistence(timeout: 5)); option.tap()
    }
    @MainActor private func type(_ text: String, into element: XCUIElement, app: XCUIApplication, direction: Direction = .below) throws {
        try reveal(element, app: app, direction: direction); element.tap(); element.typeText(text); done(app)
    }
    @MainActor private func done(_ app: XCUIApplication) {
        let button = app.buttons["import-keyboard-done"]; XCTAssertTrue(button.waitForExistence(timeout: 5)); button.tap()
    }
    @MainActor private func preview(_ app: XCUIApplication, count: Int, direction: Direction = .below) throws {
        let button = app.buttons["node-uri-preview"]; try reveal(button, app: app, direction: direction)
        XCTAssertTrue(button.isEnabled); button.tap()
        let result = app.staticTexts["node-uri-count"]; try reveal(result, app: app)
        XCTAssertTrue(result.exists)
        XCTAssertEqual(result.label, "已检查 \(count) 个节点")
    }
    @MainActor private func counters(_ app: XCUIApplication, profiles: Int) throws {
        let fetch = app.staticTexts["qr-test-fetch-count"], library = app.staticTexts["qr-test-library-count"]
        try reveal(fetch, app: app); XCTAssertEqual(fetch.label, "合成订阅请求：0")
        try reveal(library, app: app); XCTAssertEqual(library.label, "资料库配置：\(profiles)")
    }
    @MainActor private func row(_ name: String, app: XCUIApplication) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@ AND label CONTAINS %@", "profile-row-", name)).firstMatch
    }
    @MainActor private func exportFixture(_ app: XCUIApplication) throws -> String {
        let button = app.buttons["qr-test-export-fixture"]; try reveal(button, app: app); button.tap()
        let panel = app.navigationBars["FullDocumentManagerViewControllerNavigationBar"]; XCTAssertTrue(panel.waitForExistence(timeout: 15))
        capture(app, "Node-URI-actual-system-PNG-save-" + (app.launchEnvironment["VELUNE_UI_TEST_QR_KIND"] ?? "valid"))
        let save = app.buttons.matching(NSPredicate(format: "label IN %@", ["保存", "Save"])).firstMatch
        XCTAssertTrue(save.isEnabled)
        var finished = false
        for _ in 0..<2 {
            if save.exists && save.isHittable { save.tap() }
            let closed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: panel)
            if XCTWaiter.wait(for: [closed], timeout: 8) == .completed { finished = true; break }
        }
        XCTAssertTrue(finished, "系统保存面板尚未关闭")
        let notice = app.staticTexts["qr-test-fixture-notice"]; XCTAssertTrue(notice.waitForExistence(timeout: 10))
        try reveal(notice, app: app); XCTAssertTrue(notice.label.hasPrefix("合成图片已保存："))
        return notice.label.replacingOccurrences(of: "合成图片已保存：", with: "")
    }
    @MainActor private func chooseImage(_ app: XCUIApplication, filename: String) throws {
        let pick = app.buttons["qr-import-pick"]; try reveal(pick, app: app, direction: .above); pick.tap()
        XCTAssertTrue(app.navigationBars["FullDocumentManagerViewControllerNavigationBar"].waitForExistence(timeout: 15))
        let stem = (filename as NSString).deletingPathExtension
        let file = app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH %@", stem)).firstMatch
        XCTAssertTrue(file.waitForExistence(timeout: 15)); file.tap()
        XCTAssertTrue(app.staticTexts["qr-import-count"].waitForExistence(timeout: 15))
    }
    @MainActor private func reveal(_ element: XCUIElement, app: XCUIApplication, direction: Direction = .below, fully: Bool = true) throws {
        for _ in 0..<32 {
            let modal = app.navigationBars["导入配置"]
            let bar = modal.exists ? modal : app.navigationBars.firstMatch
            let top = bar.frame.maxY + 8, bottom = app.frame.maxY - 50
            var shift: CGFloat = direction == .below ? -420 : 420
            if element.exists, element.frame.width > 1, element.frame.height > 1 {
                let frame = element.frame
                if element.isHittable, frame.minY >= top, fully ? frame.maxY <= bottom : frame.minY < bottom { return }
                let delta = frame.minY < top ? top - frame.minY : bottom - frame.maxY
                if abs(delta) > 1 { shift = delta > 0 ? max(80, min(350, delta)) : min(-80, max(-350, delta)) }
            }
            // 在编辑器左侧内边距拖动，同时避开右侧滚动条的拖拽区域。
            let start = app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: app.frame.minX + 28, dy: (top + bottom) / 2))
            start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: shift)), withVelocity: .slow, thenHoldForDuration: 0.2)
        }
        let tree = XCTAttachment(string: app.debugDescription); tree.name = "Node URI missing native control"; tree.lifetime = .keepAlways; add(tree)
        XCTFail("节点导入控件未显示在可操作区域"); throw NSError(domain: "NodeURIImportUITests", code: 1)
    }
    @MainActor private func capture(_ app: XCUIApplication, _ name: String) {
        let item = XCTAttachment(screenshot: app.screenshot()); item.name = name; item.lifetime = .keepAlways; add(item)
    }
}
