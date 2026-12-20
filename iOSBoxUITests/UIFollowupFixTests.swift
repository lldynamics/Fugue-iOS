import XCTest

@MainActor
final class UIFollowupFixTests: XCTestCase {
    private func launch(_ extra: [String] = [], simple: Bool = false) -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = [
            "-ui-test-workspaces", "-ui-test-personas", "-ui-test-model-details", "-ui-test-source-layout",
            "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN",
            "-iosbox.pref.simpleDailyMode", simple ? "YES" : "NO"
        ] + extra
        app.launch()
        return app
    }

    private func reveal(_ element: XCUIElement, in container: XCUIElement, swipes: Int = 8) {
        for _ in 0..<swipes {
            if element.exists && element.isHittable { return }
            container.swipeUp()
        }
    }

    private func capture(_ name: String, app: XCUIApplication) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private func openReadingChat(_ app: XCUIApplication) {
        app.openWorkspaceDrawerIfNeeded()
        let chat = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "山路手记")).firstMatch
        XCTAssertTrue(chat.waitForExistence(timeout: 10), app.debugDescription)
        chat.tap()
    }

    private func openHistoryChat(_ title: String, in app: XCUIApplication) {
        app.openWorkspaceDrawerIfNeeded()
        let chat = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", title)).firstMatch
        XCTAssertTrue(chat.waitForExistence(timeout: 8), app.debugDescription)
        if UIDevice.current.userInterfaceIdiom == .pad {
            let sidebar = app.collectionViews["chat.history.list"]
            let footer = app.buttons["设置"].firstMatch
            for _ in 0..<3 where sidebar.exists && footer.exists && chat.frame.maxY > footer.frame.minY {
                sidebar.swipeUp()
            }
        }
        XCTAssertTrue(chat.isHittable, app.debugDescription)
        chat.tap()
    }

    func testChatAndModelPickerControlsHaveAccessibleHitTargets() throws {
        let app = launch(["-ui-audit-incomplete-currency"])
        openReadingChat(app)
        let edit = app.buttons["编辑重发"].firstMatch
        let more = app.buttons.matching(NSPredicate(format: "label == %@", "更多消息操作")).firstMatch
        XCTAssertTrue(edit.waitForExistence(timeout: 8), app.debugDescription)
        for control in [edit, more] {
            XCTAssertGreaterThanOrEqual(control.frame.width, 44, control.label)
            XCTAssertGreaterThanOrEqual(control.frame.height, 44, control.label)
        }
        app.buttons["chatComposer.model"].tap()
        let local = app.buttons["刷新 本地模型 的模型列表"]
        let legacy = app.buttons["刷新 币种缺失测试 的模型列表"]
        XCTAssertTrue(local.waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertTrue(legacy.exists, app.debugDescription)
        XCTAssertEqual(app.staticTexts.matching(identifier: "modelPicker.missingPrices").count, 1)
        let info = app.buttons["modelPicker.info.sample-a"].firstMatch
        let star = app.buttons["modelPicker.favorite.sample-a"].firstMatch
        for control in [local, legacy, info, star] {
            XCTAssertTrue(control.isHittable, control.label)
            XCTAssertGreaterThanOrEqual(control.frame.width, 44, control.label)
            XCTAssertGreaterThanOrEqual(control.frame.height, 44, control.label)
        }
        capture("Model picker after accessibility fixes", app: app)
        var issues: [String] = []
        try app.performAccessibilityAudit(for: [.hitRegion, .contrast]) { issue in
            guard let element = issue.element, element.isHittable else { return true }
            let modelControl = element.identifier.hasPrefix("modelPicker.info.")
                || element.identifier.hasPrefix("modelPicker.favorite.")
                || ["识图（本地标记）", "思考（本地标记）", "刷新 本地模型 的模型列表", "刷新 币种缺失测试 的模型列表"].contains(element.label)
            if modelControl,
               issue.compactDescription.contains("failed") || issue.compactDescription.contains("too small") {
                issues.append("\(element.label): \(issue.compactDescription)")
            }
            return true
        }
        XCTAssertTrue(issues.isEmpty, issues.joined(separator: "\n"))
    }

    func testHistoricalRoundtableExportMenuHasAccessibleHitTarget() {
        let app = launch(["-ui-audit-stale-group-model"])
        openHistoryChat("失效模型测试群", in: app)
        XCTAssertTrue(app.staticTexts["chat.archivedRoundtable"].waitForExistence(timeout: 8), app.debugDescription)
        let menu = app.buttons["更多操作"].firstMatch
        XCTAssertTrue(menu.isHittable, app.debugDescription)
        XCTAssertGreaterThanOrEqual(menu.frame.width, 44)
        XCTAssertGreaterThanOrEqual(menu.frame.height, 44)
        menu.tap()
        XCTAssertTrue(app.buttons["分享与导出"].exists)
        XCTAssertFalse(app.buttons["配置圆桌群聊角色"].exists)
    }

    func testSimpleModeHidesGroupInvitationsAndKeepsUsageReachable() {
        let groupsEnabled = ["-iosbox.pref.moduleGroupChatEnabled", "YES"]
        let app = launch(groupsEnabled, simple: true)
        app.openWorkspaceLibrary()
        app.selectWorkshopSection("好友")
        XCTAssertTrue(app.buttons["与 林舟 私聊"].waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertFalse(app.buttons["邀请 林舟 进群"].exists)
        XCTAssertFalse(app.buttons["邀请 旅人 进群"].exists)
        let closeFriends = app.navigationBars.buttons["完成"]
        if closeFriends.exists { closeFriends.tap() }
        let isPhone = UIDevice.current.userInterfaceIdiom == .phone
        XCTAssertFalse(app.buttons[isPhone ? "workspace.usage" : "用量"].exists)
        app.openWorkspaceSettings()
        _ = settingsButton("用量与费用账本", in: app)
        if isPhone { app.navigationBars["服务商与设置"].buttons["完成"].tap() }
        openHistoryChat("读书小组", in: app)
        XCTAssertTrue(app.staticTexts["chat.archivedRoundtable"].waitForExistence(timeout: 8), app.debugDescription)
        openHistoryChat("旅人私聊", in: app)
        XCTAssertTrue(app.buttons["bookChat.progress"].waitForExistence(timeout: 8), app.debugDescription)
        let menu = app.buttons["更多操作"].firstMatch
        XCTAssertTrue(menu.waitForExistence(timeout: 8), app.debugDescription)
        menu.tap()
        XCTAssertTrue(app.buttons["调整阅读进度"].waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertFalse(app.buttons["邀请进群"].exists)

        app.terminate()
        let full = launch(groupsEnabled, simple: false)
        full.openWorkspaceLibrary()
        full.selectWorkshopSection("好友")
        XCTAssertTrue(full.buttons["与 林舟 私聊"].waitForExistence(timeout: 8), full.debugDescription)
        XCTAssertFalse(full.buttons["邀请 林舟 进群"].exists)
        XCTAssertFalse(full.buttons["邀请 旅人 进群"].exists)
    }

    private func settingsButton(_ name: String, in app: XCUIApplication) -> XCUIElement {
        // On iPad, swiping the window scrolls the overview instead of the settings sidebar.
        let directory = app.collectionViews["settings.providerList"]
        XCTAssertTrue(directory.waitForExistence(timeout: 5), app.debugDescription)
        let button = directory.buttons[name]
        reveal(button, in: directory)
        XCTAssertTrue(button.isHittable, app.debugDescription)
        return button
    }

    private func openWebDAV(in app: XCUIApplication) {
        app.openWorkspaceSettings()
        settingsButton("settings.webDAV", in: app).tap()
    }

    func testWebDAVExplainsDisabledSyncAndKeepsFieldLabels() {
        let app = launch()
        openWebDAV(in: app)
        let path = app.textFields["远端文件路径"]
        XCTAssertTrue(path.waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertEqual(path.value as? String, "Fugue/fugue-sync.enc.json")
        let explanation = app.staticTexts["请先填写服务器地址、账号、密码和至少 8 位的同步加密密码。"]
        reveal(explanation, in: app)
        XCTAssertTrue(explanation.isHittable, app.debugDescription)
        XCTAssertFalse(app.switches["开启自动静默同步"].isEnabled)
        capture("WebDAV field labels and sync explanation", app: app)

        let advanced = app.buttons["高级同步操作"]
        reveal(advanced, in: app)
        XCTAssertTrue(advanced.isHittable, app.debugDescription)
        advanced.tap()
        let incremental = app.buttons["sync.incrementalPush"]
        for _ in 0..<6 where !incremental.exists { app.swipeUp() }
        XCTAssertTrue(incremental.exists, app.debugDescription)
        XCTAssertTrue(incremental.label.contains("本次增量推送"))
        XCTAssertFalse(incremental.isEnabled, "WebDAV upload requires a complete encrypted sync setup.")
    }

    func testIncompleteWebDAVConfigurationStillAllowsTurningSyncOff() {
        let app = launch(["-iosbox.pref.webDAVAutoSyncEnabled", "YES"])
        openWebDAV(in: app)
        let toggle = app.switches["开启自动静默同步"]
        let form = app.collectionViews.containing(.textField, identifier: "远端文件路径").firstMatch
        XCTAssertTrue(form.waitForExistence(timeout: 8), app.debugDescription)
        // A sliver of the row may be hittable while the switch itself is offscreen.
        let window = app.windows.firstMatch.frame
        for _ in 0..<4 {
            if toggle.exists && window.contains(toggle.frame) && toggle.isHittable { break }
            form.swipeUp(velocity: .slow)
        }
        XCTAssertTrue(toggle.isHittable && toggle.isEnabled, app.debugDescription)
        XCTAssertEqual(toggle.value as? String, "1")
        let nested = toggle.switches.firstMatch
        let control = nested.exists ? nested : toggle
        XCTAssertTrue(control.isHittable && window.contains(control.frame), app.debugDescription)
        control.tap()
        let off = NSPredicate(format: "value == %@", "0")
        wait(for: [XCTNSPredicateExpectation(predicate: off, object: toggle)], timeout: 5)
        XCTAssertEqual(toggle.value as? String, "0")
        XCTAssertFalse(toggle.isEnabled)
    }

    func testVoiceModelPresetsAreLabeledAndEasyToTap() {
        let app = launch()
        app.openWorkspaceSettings()
        let voice = app.buttons["语音转写与自然朗读"]
        reveal(voice, in: app)
        XCTAssertTrue(voice.isHittable, app.debugDescription)
        voice.tap()
        let model = app.textFields["转写模型"]
        XCTAssertTrue(model.waitForExistence(timeout: 8), app.debugDescription)
        let preset = app.buttons["gpt-4o-mini-transcribe"]
        XCTAssertTrue(preset.isHittable, app.debugDescription)
        XCTAssertGreaterThanOrEqual(preset.frame.height, 44)
        capture("Voice model controls", app: app)
        preset.tap()
        XCTAssertEqual(model.value as? String, "gpt-4o-mini-transcribe")
    }

    func testLargeTextSettingsUseReadableControls() {
        let device = XCUIDevice.shared
        let originalOrientation = device.orientation
        if UIDevice.current.userInterfaceIdiom == .pad && !originalOrientation.isLandscape {
            device.orientation = .landscapeLeft
            addTeardownBlock { @MainActor in XCUIDevice.shared.orientation = originalOrientation }
        }
        func openSettings(at size: String) -> (XCUIApplication, XCUIElement, XCUIElement) {
            let app = launch(["-UIPreferredContentSizeCategoryName", size])
            app.openWorkspaceSettings()
            let row = app.collectionViews.buttons.matching(NSPredicate(format: "label CONTAINS %@", "本地模型")).firstMatch
            let count = row.staticTexts["已启用 2 个模型"]
            XCTAssertTrue(count.waitForExistence(timeout: 8), app.debugDescription)
            return (app, row, count)
        }
        let (standard, _, standardCount) = openSettings(at: "UICTContentSizeCategoryL")
        let standardFrame = standardCount.frame
        standard.terminate()
        let (app, provider, count) = openSettings(at: "UICTContentSizeCategoryAccessibilityL")
        XCTAssertGreaterThan(count.frame.height, standardFrame.height)
        XCTAssertGreaterThan(count.frame.width, standardFrame.width)
        XCTAssertLessThanOrEqual(count.frame.maxX, provider.frame.maxX)
        capture("Large type provider row", app: app)
        let directory = app.collectionViews["settings.providerList"]
        let appearance = directory.buttons["阅读与交互偏好"]
        reveal(appearance, in: directory)
        XCTAssertTrue(appearance.isHittable, app.debugDescription)
        appearance.tap()
        let form = app.collectionViews["settings.appearance.form"]
        XCTAssertTrue(form.waitForExistence(timeout: 8), app.debugDescription)
        let large = form.buttons["大字"]
        reveal(large, in: form)
        XCTAssertTrue(large.isHittable, app.debugDescription)
        XCTAssertGreaterThanOrEqual(large.frame.height, 44)
        capture("Large type reading size choices", app: app)
        large.tap()
        XCTAssertTrue(large.isSelected)
    }
}
