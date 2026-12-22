import XCTest
import CoreImage

final class SubscriptionLinkJourneyTests: XCTestCase {
    @MainActor func testLightLinkCopySystemPasteQRCodeAndShareCancellation() async throws {
        try await journey(darkLarge: false)
    }
    @MainActor func testDarkMaximumTypeLinkQRCodeAndForegroundReset() async throws {
        try await journey(darkLarge: true)
    }
    @MainActor func testLongLinkRetainsCopyAndShareWithoutTruncatedQR() throws {
        let app = application(darkLarge: false); app.launchEnvironment["VELUNE_UI_TEST_SUBSCRIPTION_LONG"] = "1"
        app.launch(); try open(app)
        try reveal(app.buttons["subscription-link-qr-show"], app: app); app.buttons["subscription-link-qr-show"].tap()
        let failure = app.staticTexts["subscription-link-qr-error"]; XCTAssertTrue(failure.waitForExistence(timeout: 15))
        XCTAssertTrue(failure.label.contains("链接过长")); try reveal(failure, app: app)
        capture(app, "Link-QR-capacity-error-light")
        XCTAssertFalse(app.images["subscription-link-qr"].exists)
        try reveal(app.buttons["subscription-link-copy"], app: app); XCTAssertTrue(app.buttons["subscription-link-copy"].isEnabled)
        try reveal(app.buttons["subscription-link-share"], app: app); XCTAssertTrue(app.buttons["subscription-link-share"].isEnabled)
    }
    @MainActor private func journey(darkLarge: Bool) async throws {
        let theme = darkLarge ? "dark-large" : "light"
        let app = application(darkLarge: darkLarge); app.launch(); try open(app)
        capture(app, "Link-first-viewport-" + theme)
        let revealButton = app.buttons["subscription-link-reveal"]
        try reveal(revealButton, app: app); XCTAssertEqual(revealButton.label, "显示完整链接")
        revealButton.tap()
        let text = app.staticTexts["subscription-link-text"]; try reveal(text, app: app)
        XCTAssertEqual(text.label, "https://example.invalid/synthetic")
        capture(app, "Link-explicit-address-" + theme)
        try reveal(app.buttons["subscription-link-copy"], app: app); app.buttons["subscription-link-copy"].tap()
        try reveal(app.staticTexts["subscription-link-copy-notice"], app: app)
        XCTAssertEqual(app.staticTexts["subscription-link-copy-notice"].label, "已复制订阅链接。")
        try shareAndCancel(app, identifier: "subscription-link-share", name: "Link-system-text-share-" + theme)
        try reveal(app.buttons["subscription-link-qr-show"], app: app); app.buttons["subscription-link-qr-show"].tap()
        let code = app.images["subscription-link-qr"]; XCTAssertTrue(code.waitForExistence(timeout: 15)); try reveal(code, app: app)
        let screenshot = app.screenshot()
        let attachment = XCTAttachment(screenshot: screenshot); attachment.name = "Link-real-QR-" + theme; attachment.lifetime = .keepAlways; add(attachment)
        let image = try XCTUnwrap(CIImage(data: screenshot.pngRepresentation))
        let detector = try XCTUnwrap(CIDetector(ofType: CIDetectorTypeQRCode, context: CIContext(),
                                              options: [CIDetectorAccuracy: CIDetectorAccuracyHigh]))
        let decoded = detector.features(in: image).compactMap { ($0 as? CIQRCodeFeature)?.messageString }
        XCTAssertEqual(decoded, ["https://example.invalid/synthetic"])
        try shareAndCancel(app, identifier: "subscription-link-qr-share", name: "Link-system-PNG-share-" + theme)
        XCUIDevice.shared.press(.home); app.activate()
        try reveal(revealButton, app: app); XCTAssertEqual(revealButton.label, "显示完整链接")
        try reveal(app.buttons["subscription-link-qr-show"], app: app)
        capture(app, "Link-foreground-hidden-" + theme)
        back(app); back(app)
        app.buttons["import-profile"].tap()
        let field = app.textFields["HTTPS 订阅地址"]; XCTAssertTrue(field.waitForExistence(timeout: 10))
        field.tap(); field.press(forDuration: 1.2)
        let paste = app.descendants(matching: .any).matching(NSPredicate(format: "label IN %@", ["粘贴", "Paste"])).firstMatch
        XCTAssertTrue(paste.waitForExistence(timeout: 5)); paste.tap()
        XCTAssertEqual(field.value as? String, "https://example.invalid/synthetic")
        capture(app, "Link-copied-value-in-system-paste-" + theme)
        app.navigationBars.buttons["取消"].tap()
        app.terminate(); app.launch(); try open(app)
        try reveal(app.buttons["subscription-link-reveal"], app: app)
        XCTAssertEqual(app.buttons["subscription-link-reveal"].label, "显示完整链接")
        capture(app, "Link-reopened-hidden-" + theme)
    }
    @MainActor private func application(darkLarge: Bool) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["VELUNE_UI_TEST_ROOT"] = UUID().uuidString
        app.launchEnvironment["VELUNE_UI_TEST_REVISION"] = "1"
        app.launchEnvironment["VELUNE_UI_TEST_REVISION_REMOTE"] = "1"
        app.launchArguments = ["-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        if darkLarge {
            app.launchEnvironment["VELUNE_UI_TEST_DARK"] = "1"
            app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
        }
        return app
    }
    @MainActor private func open(_ app: XCUIApplication) throws {
        XCTAssertTrue(app.tabBars.buttons["配置"].waitForExistence(timeout: 20)); app.tabBars.buttons["配置"].tap()
        let row = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "profile-row-")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 15)); row.tap()
        let manage = app.buttons["管理与分享"]; try reveal(manage, app: app); manage.tap()
        let link = app.buttons["subscription-link-navigation"]; try reveal(link, app: app); link.tap()
        XCTAssertTrue(app.navigationBars["订阅链接与二维码"].waitForExistence(timeout: 15))
    }
    @MainActor private func shareAndCancel(_ app: XCUIApplication, identifier: String, name: String) throws {
        let share = app.buttons[identifier]; try reveal(share, app: app); share.tap()
        let popover = app.popovers.firstMatch
        XCTAssertTrue(popover.waitForExistence(timeout: 15)); capture(app, name)
        let frame = popover.frame; XCTAssertGreaterThan(frame.minX - app.frame.minX, 1)
        app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: (frame.minX + app.frame.minX) / 2, dy: frame.midY)).tap()
        expectation(for: NSPredicate(format: "exists == false"), evaluatedWith: popover); waitForExpectations(timeout: 10)
    }
    @MainActor private func back(_ app: XCUIApplication) { app.navigationBars.buttons.element(boundBy: 0).tap() }
    @MainActor private func reveal(_ element: XCUIElement, app: XCUIApplication) throws {
        for up in [true, false] {
            for _ in 0..<24 {
                let top = app.navigationBars.firstMatch.frame.maxY + 8
                let bottom = app.tabBars.firstMatch.frame.minY - 8
                var shift: CGFloat = up ? -320 : 320
                if element.exists {
                    let frame = element.frame
                    if element.isHittable, frame.minY >= top, frame.maxY <= bottom { return }
                    let delta = frame.minY < top ? top - frame.minY : min(0, bottom - frame.maxY)
                    if abs(delta) >= 1 { shift = delta > 0 ? max(32, min(250, delta)) : min(-32, max(-250, delta)) }
                }
                // 表单中央拖动，避开系统右侧滚动指示器；短拖动也须越过原生手势阈值。
                let start = app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: app.frame.midX, dy: (top + bottom) / 2))
                start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: shift)),
                            withVelocity: .slow, thenHoldForDuration: 0.2)
            }
        }
        let tree = XCTAttachment(string: app.debugDescription); tree.name = "Link missing native control"; tree.lifetime = .keepAlways; add(tree)
        XCTFail("订阅链接控件未完整显示"); throw NSError(domain: "VeluneLinkUITests", code: 1)
    }
    @MainActor private func capture(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot()); attachment.name = name; attachment.lifetime = .keepAlways; add(attachment)
    }
}
