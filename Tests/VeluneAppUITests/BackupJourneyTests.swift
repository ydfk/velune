import XCTest

final class BackupJourneyTests: XCTestCase {
    @MainActor func testEncryptedExportRestoreAndRelaunch() throws { try journey(darkLarge: false, independent: false) }
    @MainActor func testIndependentBackupWrongPasswordThenRestoreDarkLargeType() throws { try journey(darkLarge: true, independent: true) }
    @MainActor private func journey(darkLarge: Bool, independent: Bool) throws {
        let app = XCUIApplication()
        app.launchEnvironment["VELUNE_UI_TEST_ROOT"] = UUID().uuidString
        app.launchEnvironment["VELUNE_UI_TEST_OFFLINE"] = "1"
        app.launchEnvironment["VELUNE_UI_TEST_BACKUP"] = "1"
        app.launchArguments = ["-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        if darkLarge {
            app.launchEnvironment["VELUNE_UI_TEST_DARK"] = "1"
            app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
        }
        let password = "velune test fixture"
        if independent {
            let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "backup-v1-vector", withExtension: "json"))
            let values = try JSONDecoder().decode([String: String].self, from: Data(contentsOf: url))
            let hex = try XCTUnwrap(values["fileHex"])
            var data = Data(), index = hex.startIndex
            while index < hex.endIndex {
                let end = hex.index(index, offsetBy: 2)
                data.append(try XCTUnwrap(UInt8(hex[index..<end], radix: 16))); index = end
            }
            app.launchEnvironment["VELUNE_UI_TEST_BACKUP_VECTOR"] = data.base64EncodedString()
        }
        app.launch()
        try openBackup(app)
        if independent {
            let fixture = app.buttons["backup-synthetic-file"]
            XCTAssertTrue(fixture.waitForExistence(timeout: 10)); fixture.tap()
        } else {
            let pass = app.secureTextFields.matching(identifier: "backup-export-password").firstMatch
            try reveal(pass, in: app); pass.tap(); pass.typeText(password)
            let confirm = app.secureTextFields.matching(identifier: "backup-export-confirmation").firstMatch
            try reveal(confirm, in: app); confirm.tap(); confirm.typeText(password)
            let export = app.buttons["backup-export"]
            try reveal(export, in: app); XCTAssertTrue(export.isEnabled); export.tap()
            let saved = app.descendants(matching: .any)["backup-export-saved"].firstMatch
            try reveal(saved, in: app, hit: false)
            XCTAssertTrue(saved.waitForExistence(timeout: 15))
            let method = app.segmentedControls["backup-method"]
            try reveal(method, in: app, upward: false); method.buttons["恢复"].tap()
        }
        let input = app.secureTextFields.matching(identifier: "backup-import-password").firstMatch
        try reveal(input, in: app); input.tap(); input.typeText(independent ? "incorrect fixture password" : password)
        let read = app.buttons["backup-read"]
        try reveal(read, in: app); read.tap()
        if independent {
            let failure = app.staticTexts["backup-error"]
            try reveal(failure, in: app, upward: false, hit: false)
            XCTAssertTrue(failure.waitForExistence(timeout: 15))
            XCTAssertTrue(failure.label.contains("口令不正确"))
            try reveal(input, in: app); input.tap(); input.typeText(password)
            try reveal(read, in: app); read.tap()
        }
        let preview = app.staticTexts["backup-preview"]
        try reveal(preview, in: app, upward: false, hit: false)
        XCTAssertTrue(preview.waitForExistence(timeout: 15))
        XCTAssertFalse(app.switches["backup-join-sync"].exists)
        let restore = app.buttons["backup-restore"]
        try reveal(restore, in: app); XCTAssertTrue(restore.isEnabled); restore.tap()
        let completed = app.descendants(matching: .any)["backup-restored"].firstMatch
        try reveal(completed, in: app, upward: false, hit: false)
        XCTAssertTrue(completed.waitForExistence(timeout: 15))
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = darkLarge ? "Backup restored dark large type" : "Backup restored light"
        attachment.lifetime = .keepAlways; add(attachment)
        app.terminate(); app.launch()
        XCTAssertTrue(app.tabBars.buttons["配置"].waitForExistence(timeout: 15)); app.tabBars.buttons["配置"].tap()
        if independent {
            let restored = app.staticTexts["Interop fixture"].firstMatch
            try reveal(restored, in: app, hit: false); XCTAssertTrue(restored.exists)
        } else {
            let rows = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "profile-row-")).allElementsBoundByIndex
            XCTAssertEqual(Set(rows.map(\.identifier)).count, 2)
        }
        app.tabBars.buttons["概览"].tap()
        let selected = app.descendants(matching: .any).matching(identifier: "overview-profile-summary").firstMatch
        try reveal(selected, in: app, hit: false)
        XCTAssertTrue(selected.label.contains("Node UI fixture") || (selected.value as? String)?.contains("Node UI fixture") == true)
    }
    @MainActor private func openBackup(_ app: XCUIApplication) throws {
        XCTAssertTrue(app.tabBars.buttons["设置"].waitForExistence(timeout: 15)); app.tabBars.buttons["设置"].tap()
        let link = app.buttons["backup-settings-link"]
        XCTAssertTrue(link.waitForExistence(timeout: 15)); link.tap()
    }
    @MainActor private func reveal(_ target: XCUIElement, in app: XCUIApplication, upward: Bool = true, hit: Bool = true) throws {
        for _ in 0..<18 {
            if target.exists && (!hit || target.isHittable) { return }
            if upward { app.swipeUp() } else { app.swipeDown() }
        }
        XCTFail("无法滚动到备份控件：\(target.identifier)")
        throw NSError(domain: "VeluneBackupUITests", code: 1)
    }
}
