import XCTest

@MainActor
final class UIFollowupFixTests: XCTestCase {
    private func launch(_ extra: [String] = [], language: String = "zh-Hans", simple: Bool = false) -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = [
            "-ui-test-workspaces", "-ui-test-personas", "-ui-test-model-details", "-ui-test-source-layout",
            "-AppleLanguages", "(\(language))", "-AppleLocale", language == "en" ? "en_US" : "zh_CN",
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
            let sidebar = app.collectionViews.containing(.button, identifier: "pad.space.chat").firstMatch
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
        for control in [local, legacy] {
            XCTAssertGreaterThanOrEqual(control.frame.width, 44, control.label)
            XCTAssertGreaterThanOrEqual(control.frame.height, 44, control.label)
        }
        capture("Model picker after accessibility fixes", app: app)
        var issues: [String] = []
        try app.performAccessibilityAudit(for: [.hitRegion, .contrast]) { issue in
            guard let element = issue.element, element.isHittable else { return true }
            if ["识图", "思考", "刷新 本地模型 的模型列表", "刷新 币种缺失测试 的模型列表"].contains(element.label),
               issue.compactDescription.contains("failed") || issue.compactDescription.contains("too small") {
                issues.append("\(element.label): \(issue.compactDescription)")
            }
            return true
        }
        XCTAssertTrue(issues.isEmpty, issues.joined(separator: "\n"))
    }

    func testGroupColorChoicesHaveRoomAndKeepSelection() {
        let app = launch(["-ui-audit-stale-group-model"])
        app.openWorkspaceDrawerIfNeeded()
        let group = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "失效模型测试群")).firstMatch
        XCTAssertTrue(group.waitForExistence(timeout: 10), app.debugDescription)
        group.tap()
        let title = app.navigationBars.buttons.matching(NSPredicate(format: "label CONTAINS %@", "失效模型测试群")).firstMatch
        XCTAssertTrue(title.waitForExistence(timeout: 8), app.debugDescription)
        title.tap()
        let member = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "测试成员")).firstMatch
        let mix = app.buttons["一键混搭模型"]
        reveal(mix, in: app)
        XCTAssertTrue(mix.isHittable, app.debugDescription)
        XCTAssertGreaterThanOrEqual(mix.frame.height, 44)
        reveal(member, in: app)
        XCTAssertTrue(member.isHittable, app.debugDescription)
        member.tap()
        let first = app.buttons["颜色方案 1"]
        reveal(first, in: app)
        XCTAssertTrue(first.isHittable, app.debugDescription)
        for index in 1...6 {
            let color = app.buttons["颜色方案 \(index)"]
            XCTAssertTrue(color.exists, app.debugDescription)
            XCTAssertGreaterThanOrEqual(color.frame.width, 44)
            XCTAssertGreaterThanOrEqual(color.frame.height, 44)
        }
        let second = app.buttons["颜色方案 2"]
        second.tap()
        XCTAssertTrue(second.isSelected)
        capture("Group color choices", app: app)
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
        let usage = app.buttons["用量与费用账本"]
        reveal(usage, in: app)
        XCTAssertTrue(usage.isHittable, app.debugDescription)
        if isPhone { app.navigationBars["服务商与设置"].buttons["完成"].tap() }
        openHistoryChat("读书小组", in: app)
        XCTAssertTrue(app.navigationBars.buttons.matching(NSPredicate(format: "label CONTAINS %@", "读书小组")).firstMatch.waitForExistence(timeout: 8))

        app.terminate()
        let full = launch(groupsEnabled, simple: false)
        full.openWorkspaceLibrary()
        full.selectWorkshopSection("好友")
        XCTAssertTrue(full.buttons["邀请 林舟 进群"].waitForExistence(timeout: 8), full.debugDescription)
        XCTAssertTrue(full.buttons["邀请 旅人 进群"].exists)
    }

    func testWebDAVExplainsDisabledSyncAndKeepsFieldLabels() {
        let app = launch()
        app.openWorkspaceSettings()
        let webDAV = app.buttons["WebDAV 加密云同步"]
        reveal(webDAV, in: app)
        XCTAssertTrue(webDAV.isHittable, app.debugDescription)
        webDAV.tap()
        let path = app.textFields["远端文件路径"]
        XCTAssertTrue(path.waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertEqual(path.value as? String, "Fugue/fugue-sync.enc.json")
        let explanation = app.staticTexts["请先填写服务器地址、账号、密码和至少 8 位的同步加密密码。"]
        reveal(explanation, in: app)
        XCTAssertTrue(explanation.isHittable, app.debugDescription)
        XCTAssertFalse(app.switches["开启自动静默同步"].isEnabled)
        capture("WebDAV field labels and sync explanation", app: app)
    }

    func testIncompleteWebDAVConfigurationStillAllowsTurningSyncOff() {
        let app = launch(["-iosbox.pref.webDAVAutoSyncEnabled", "YES"])
        app.openWorkspaceSettings()
        let webDAV = app.buttons["WebDAV 加密云同步"]
        reveal(webDAV, in: app)
        XCTAssertTrue(webDAV.isHittable, app.debugDescription)
        webDAV.tap()
        let toggle = app.switches["开启自动静默同步"]
        reveal(toggle, in: app)
        XCTAssertTrue(toggle.isHittable && toggle.isEnabled, app.debugDescription)
        XCTAssertEqual(toggle.value as? String, "1")
        toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.95, dy: 0.5)).tap()
        XCTAssertEqual(toggle.value as? String, "0")
    }

    func testProviderNameAndAPIKeyVisibilityControlRemainAccessible() {
        let app = launch()
        app.openWorkspaceSettings()
        let provider = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "本地模型")).firstMatch
        XCTAssertTrue(provider.waitForExistence(timeout: 8), app.debugDescription)
        provider.tap()
        let name = app.textFields["服务商名称"]
        XCTAssertTrue(name.waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertEqual(name.value as? String, "本地模型")
        let showKey = app.buttons["显示 API Key"]
        reveal(showKey, in: app)
        XCTAssertTrue(showKey.isHittable, app.debugDescription)
        XCTAssertGreaterThanOrEqual(showKey.frame.width, 44)
        XCTAssertGreaterThanOrEqual(showKey.frame.height, 44)
        showKey.tap()
        XCTAssertTrue(app.buttons["隐藏 API Key"].exists)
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

    func testSimpleModeAlsoHidesInvitationsInBookFriendChat() {
        let app = launch(["-iosbox.pref.moduleGroupChatEnabled", "YES"], simple: true)
        openHistoryChat("旅人私聊", in: app)
        XCTAssertTrue(app.buttons["bookChat.progress"].waitForExistence(timeout: 8), app.debugDescription)
        let menu = app.buttons["更多操作"].firstMatch
        XCTAssertTrue(menu.waitForExistence(timeout: 8), app.debugDescription)
        menu.tap()
        XCTAssertTrue(app.buttons["调整阅读进度"].waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertFalse(app.buttons["邀请进群"].exists)
    }

    func testEnglishUsageHasSingularAndPluralRequests() {
        for (arguments, expected) in [
            (["-ui-test-unpriced-usage"], "Missing usage or pricing: 1 request (not counted as free)"),
            (["-ui-audit-tiny-cost"], "Missing usage or pricing: 0 requests (not counted as free)")
        ] {
            let app = launch(arguments, language: "en")
            let workshop = app.buttons["workspace.tab.library"]
            if workshop.isHittable { workshop.tap() }
            app.buttons["Usage"].firstMatch.tap()
            let text = app.staticTexts[expected]
            reveal(text, in: app)
            XCTAssertTrue(text.exists, app.debugDescription)
            app.terminate()
        }
    }
}
