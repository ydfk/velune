import CryptoKit
import XCTest

final class LocalResourceJourneyTests: XCTestCase {
    @MainActor func testActualFileSelectionPrepareReplacePersistAndRemove() throws {
        let app = application(); app.launch(); try open(app)
        let nodes = try export(app, key:"nodes"), invalid = try export(app,key:"invalid")
        let rules = try export(app,key:"rules"), replacement = try export(app,key:"replacement")
        try choose(app, kind:"proxy",name:"nodes",filename:nodes)
        try expectMissing(app,1)
        try choose(app,kind:"rule",name:"domains",filename:invalid)
        try expectMissing(app,0)
        let prepare = app.buttons["local-resource-prepare"]; try reveal(prepare,app:app,up:false); prepare.tap()
        let failure = app.staticTexts["local-resource-error"]; try reveal(failure,app:app,up:false)
        XCTAssertTrue(failure.label.contains("校验")); XCTAssertFalse(app.descendants(matching:.any)["local-resource-prepared-at"].firstMatch.exists)
        capture(app,"Local input saved but invalid provider")
        try choose(app,kind:"rule",name:"domains",filename:rules)
        try reveal(prepare,app:app,up:false); prepare.tap(); try expectPrepared(app)
        capture(app,"Local attachments prepared light")
        app.terminate(); app.launch(); try open(app); try expectPrepared(app)
        try choose(app,kind:"rule",name:"domains",filename:replacement)
        let unprepared = app.staticTexts["local-resource-unprepared"]; try reveal(unprepared,app:app,up:false)
        XCTAssertTrue(unprepared.exists); try expectMissing(app,0)
        capture(app,"Local attachment replacement needs new preparation")
        let retainedNode = app.descendants(matching:.any)["local-resource-file-" + id("proxy","nodes")].firstMatch
        try reveal(retainedNode,app:app)
        XCTAssertTrue(retainedNode.exists && retainedNode.isHittable)
        XCTAssertTrue(retainedNode.label.contains("46") || (retainedNode.value as? String)?.contains("46") == true)
        capture(app,"Local single file replaced retains other input")
        try reveal(app.buttons["local-resource-prepare"],app:app); app.buttons["local-resource-prepare"].tap(); try expectPrepared(app)
        let remove = app.buttons["local-resource-remove"]; try reveal(remove,app:app); remove.tap()
        let alert = app.alerts.firstMatch; XCTAssertTrue(alert.waitForExistence(timeout:5)); alert.buttons["取消"].tap()
        try expectPrepared(app); remove.tap(); alert.buttons["移除附件"].tap()
        try expectMissing(app,2); capture(app,"Local attachments removed")
        app.terminate(); app.launch(); try open(app); try expectMissing(app,2)
    }
    @MainActor func testSystemPickerCancellationKeepsPreparedInputs() throws {
        let app = application(prepared:true); app.launch(); try open(app); try expectPrepared(app)
        let choose = app.buttons["local-resource-choose-" + id("rule","domains")]
        try reveal(choose,app:app); choose.tap(); try cancelPicker(app)
        try expectMissing(app,0); try expectPrepared(app)
        XCTAssertFalse(app.staticTexts["local-resource-error"].exists); capture(app,"Local system picker cancellation")
    }
    @MainActor func testMaximumTypeDarkPreparedInputsAndRemovalCancel() throws {
        let app = application(prepared:true)
        app.launchEnvironment["VELUNE_UI_TEST_DARK"] = "1"
        app.launchArguments += ["-UIPreferredContentSizeCategoryName","UICTContentSizeCategoryAccessibilityXXXL"]
        app.launch(); try open(app,wait:false)
        capture(app,"Local attachments dark large first viewport")
        try reveal(app.descendants(matching:.any)["local-resource-missing"].firstMatch,app:app)
        try expectMissing(app,0)
        try reveal(app.descendants(matching:.any)["local-resource-prepared-at"].firstMatch,app:app)
        try expectPrepared(app)
        let choose = app.buttons["local-resource-choose-" + id("rule","domains")]
        try reveal(choose,app:app); capture(app,"Local attachments dark large file action")
        let remove = app.buttons["local-resource-remove"]; try reveal(remove,app:app,up:false); remove.tap()
        let alert = app.alerts.firstMatch; XCTAssertTrue(alert.waitForExistence(timeout:5)); capture(app,"Local attachment removal confirmation dark large"); alert.buttons["取消"].tap()
        try expectPrepared(app)
    }
    @MainActor func testCancelOwnedReadBeforeActualFileAccessAndRetry() throws {
        let app = application()
        app.launchEnvironment["VELUNE_UI_TEST_LOCAL_READ_DELAY"] = "1"
        app.launch(); try open(app)
        let nodes = try export(app,key:"nodes")
        try choose(app,kind:"proxy",name:"nodes",filename:nodes,wait:false)
        let cancel = app.buttons["local-resource-cancel"]; try reveal(cancel,app:app,up:false); cancel.tap()
        let failure = app.staticTexts["local-resource-error"]; try reveal(failure,app:app,up:false)
        XCTAssertTrue(failure.label.contains("取消")); try expectMissing(app,2); capture(app,"Local file read cancellation before access")
        let reload = app.buttons["local-resource-reload"]; reload.tap()
        try choose(app,kind:"proxy",name:"nodes",filename:nodes); try expectMissing(app,1)
    }
    @MainActor func testExplicitDeferredImportIsDefaultOffAndUsesRealLibrary() throws {
        let app = application(); app.launchEnvironment["VELUNE_UI_TEST_LOCAL_EMPTY"] = "1"; app.launch()
        XCTAssertTrue(app.tabBars.buttons["配置"].waitForExistence(timeout:15)); app.tabBars.buttons["配置"].tap()
        let add = app.buttons["import-profile"]; XCTAssertTrue(add.waitForExistence(timeout:10)); add.tap()
        app.segmentedControls["import-method"].buttons["文本"].tap()
        let name = app.textFields["import-name"]; name.tap(); name.typeText("Deferred UI import")
        let editor = app.textViews["import-yaml"]; editor.tap(); editor.typeText("""
        mode: rule
        proxy-providers:
          nodes:
            type: file
            path: local/nodes.yaml
        proxy-groups:
          - name: Choice
            type: select
            use: [nodes]
        rules:
          - MATCH,Choice
        """)
        let deferred = app.switches["import-defer-resources"]; try reveal(deferred,app:app)
        XCTAssertEqual(deferred.value as? String,"0")
        app.buttons["import-confirm"].tap()
        let missing = app.staticTexts.matching(NSPredicate(format:"label CONTAINS %@", "本地资源")).firstMatch
        XCTAssertTrue(missing.waitForExistence(timeout:15))
        try reveal(deferred,app:app,up:false)
        let thumb = deferred.switches.firstMatch
        if thumb.exists { thumb.tap() } else { deferred.coordinate(withNormalizedOffset: CGVector(dx:0.9,dy:0.5)).tap() }
        expectation(for:NSPredicate(format:"value == %@", "1"),evaluatedWith:deferred); waitForExpectations(timeout:5)
        capture(app,"Explicit deferred import option enabled")
        app.buttons["import-confirm"].tap()
        let row = app.buttons.matching(NSPredicate(format:"identifier BEGINSWITH %@ AND label CONTAINS %@", "profile-row-","Deferred UI import")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout:15)); row.tap()
        app.buttons["profile-resources-link"].tap()
        let link = app.buttons["local-resource-link"]; XCTAssertTrue(link.waitForExistence(timeout:15)); link.tap()
        try expectMissing(app,1); capture(app,"Explicit deferred resource import")
    }

    @MainActor private func application(prepared:Bool = false) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["VELUNE_UI_TEST_ROOT"] = UUID().uuidString
        app.launchEnvironment["VELUNE_UI_TEST_LOCAL_ATTACHMENTS"] = "1"
        if prepared { app.launchEnvironment["VELUNE_UI_TEST_LOCAL_PREPARED"] = "1" }
        app.launchArguments = ["-AppleLanguages","(zh-Hans)","-AppleLocale","zh_CN"]
        return app
    }
    @MainActor private func open(_ app:XCUIApplication,wait:Bool = true) throws {
        XCTAssertTrue(app.tabBars.buttons["配置"].waitForExistence(timeout:20)); app.tabBars.buttons["配置"].tap()
        let row = app.buttons.matching(NSPredicate(format:"identifier BEGINSWITH %@ AND label CONTAINS %@", "profile-row-","本地附件测试配置")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout:15)); row.tap()
        app.buttons["profile-resources-link"].tap()
        let link = app.buttons["local-resource-link"]; XCTAssertTrue(link.waitForExistence(timeout:15)); link.tap()
        if wait { try reveal(app.descendants(matching:.any)["local-resource-missing"].firstMatch,app:app) }
    }
    @MainActor private func export(_ app:XCUIApplication,key:String) throws -> String {
        let action = app.buttons["local-fixture-export-" + key]; try reveal(action,app:app); action.tap()
        let name = app.textFields["DOCPicker.filenameTextField"]
        XCTAssertTrue(name.waitForExistence(timeout:15)); let filename = try XCTUnwrap(name.value as? String)
        let save = app.buttons.matching(NSPredicate(format:"label IN %@",["保存","Save"])).firstMatch
        XCTAssertTrue(save.isEnabled); save.tap()
        let saved = app.descendants(matching:.any)["local-fixture-export-result"].firstMatch
        try reveal(saved,app:app); XCTAssertTrue(saved.exists)
        XCTAssertTrue(saved.label.contains("Velune Local")); XCTAssertTrue(saved.label.hasPrefix("Velune Local " + key))
        _ = filename; return saved.label
    }
    @MainActor private func choose(_ app:XCUIApplication,kind:String,name:String,filename:String,wait:Bool = true) throws {
        let choose = app.buttons["local-resource-choose-" + id(kind,name)]; try reveal(choose,app:app,up:false); choose.tap()
        let bar = app.navigationBars["FullDocumentManagerViewControllerNavigationBar"]; XCTAssertTrue(bar.waitForExistence(timeout:15))
        let picker = app.collectionViews["File View"]
        XCTAssertTrue(picker.waitForExistence(timeout:15))
        let file = picker.cells.matching(NSPredicate(format:"identifier BEGINSWITH %@ OR label BEGINSWITH %@",filename,filename)).firstMatch
        var visible = false
        for upward in [true,false] {
            for _ in 0..<12 {
                let top = max(picker.frame.minY,bar.frame.maxY), bottom = min(picker.frame.maxY,app.frame.maxY - 34)
                if file.exists && file.isHittable && file.frame.minY >= top && file.frame.maxY <= bottom { visible = true; break }
                if upward { picker.swipeUp() } else { picker.swipeDown() }
            }
            if visible { break }
        }
        guard visible else {
            let tree = XCTAttachment(string:app.debugDescription); tree.name = "Local file picker missing visible cell"; tree.lifetime = .keepAlways; add(tree)
            XCTFail("系统文件面板未找到可见文件"); throw NSError(domain:"LocalResourceUITests",code:2)
        }
        file.tap()
        if wait {
            let notice = app.staticTexts["local-resource-notice"]
            try reveal(notice,app:app,up:false)
            XCTAssertTrue(notice.waitForExistence(timeout:20))
        }
    }
    @MainActor private func cancelPicker(_ app:XCUIApplication) throws {
        let bar = app.navigationBars["FullDocumentManagerViewControllerNavigationBar"]; XCTAssertTrue(bar.waitForExistence(timeout:15)); bar.swipeDown()
        expectation(for:NSPredicate(format:"exists == false"),evaluatedWith:bar); waitForExpectations(timeout:10)
    }
    @MainActor private func expectMissing(_ app:XCUIApplication,_ count:Int) throws {
        let value = app.descendants(matching:.any)["local-resource-missing"].firstMatch; try reveal(value,app:app,up:false)
        expectation(for:NSPredicate(format:"label CONTAINS %@",String(count)),evaluatedWith:value); waitForExpectations(timeout:20)
    }
    @MainActor private func expectPrepared(_ app:XCUIApplication) throws {
        let value = app.descendants(matching:.any)["local-resource-prepared-at"].firstMatch; try reveal(value,app:app,up:false)
        XCTAssertTrue(value.exists)
    }
    private func id(_ kind:String,_ name:String) -> String { SHA256.hash(data:Data((kind + "\0" + name).utf8)).map { String(format:"%02x",$0) }.joined() + ".dat" }
    @MainActor private func reveal(_ target:XCUIElement,app:XCUIApplication,up:Bool = true) throws {
        // 目标可能在当前视口上方或下方；先按调用方方向查找，再有界反向一次。
        for (pass,upward) in [up,!up].enumerated() {
            for _ in 0..<(pass == 0 ? 5 : 25) {
                let lower = app.keyboards.firstMatch.exists ? app.keyboards.firstMatch.frame.minY : (app.tabBars.firstMatch.exists ? app.tabBars.firstMatch.frame.minY : app.frame.maxY - 34)
                let upper = app.navigationBars.firstMatch.exists ? app.navigationBars.firstMatch.frame.maxY : app.frame.minY
                if target.exists && target.isHittable && target.frame.minY >= upper && target.frame.maxY < lower - 4 { return }
                if upward { app.swipeUp() } else { app.swipeDown() }
            }
        }
        let tree = XCTAttachment(string:app.debugDescription); tree.name = "Local resource missing control"; tree.lifetime = .keepAlways; add(tree)
        XCTFail("本地附件控件未出现"); throw NSError(domain:"LocalResourceUITests",code:1)
    }
    @MainActor private func capture(_ app:XCUIApplication,_ name:String) {
        let shot = XCTAttachment(screenshot:app.screenshot()); shot.name = name; shot.lifetime = .keepAlways; add(shot)
    }
}
