import UIKit
import XCTest

@MainActor
final class UIAuditRegressionTests: XCTestCase {
    private func launch(_ arguments: [String] = []) -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-ui-test-workspaces", "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"] + arguments
        app.launch()
        return app
    }

    func testOpenTokenSavingsSettings() {
        let app = launch()
        app.openWorkspaceSettings()
        let entry = app.buttons["Token 用量与节省"].firstMatch
        for _ in 0..<6 where !entry.isHittable {
            let list = app.collectionViews.containing(.button, identifier: "阅读与交互偏好").firstMatch
            if list.exists { list.swipeUp() } else { app.swipeUp() }
        }
        XCTAssertTrue(entry.isHittable, app.debugDescription)
        entry.tap()
        let explanation = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "较早聊天正文预算")).firstMatch
        let row = app.switches["重复工具结果只发引用"]
        XCTAssertTrue(row.waitForExistence(timeout: 6), app.debugDescription)
        let control = row.switches.firstMatch.exists ? row.switches.firstMatch : row
        let preset = app.segmentedControls["savings.preset"]
        let standard = preset.buttons["默认"]
        let economy = preset.buttons["省 Token"]
        let custom = preset.buttons["自定义"]
        let initial = [standard, economy, custom].first(where: { $0.isSelected })
        XCTAssertNotNil(initial)
        let details = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "重复工具结果只发引用。个人记忆")).firstMatch
        let showDetails = app.buttons["查看详情"]
        let hideDetails = app.buttons["收起详情"]
        func assertExplanationHidden() {
            XCTAssertFalse(explanation.exists)
            XCTAssertFalse(showDetails.exists)
            XCTAssertFalse(hideDetails.exists)
            XCTAssertFalse(details.exists)
        }

        custom.tap()
        assertExplanationHidden()
        let customValue = control.value as? String
        economy.tap()
        XCTAssertTrue(explanation.waitForExistence(timeout: 3) && explanation.isHittable)
        XCTAssertEqual(control.value as? String, "1")
        XCTAssertFalse(details.exists)
        showDetails.tap()
        XCTAssertTrue(details.waitForExistence(timeout: 3))
        XCTAssertTrue(economy.isSelected)
        standard.tap()
        assertExplanationHidden()
        XCTAssertEqual(control.value as? String, "0")
        economy.tap()
        XCTAssertTrue(showDetails.isHittable)
        XCTAssertFalse(details.exists)
        showDetails.tap()
        hideDetails.tap()
        XCTAssertFalse(details.exists)
        custom.tap()
        assertExplanationHidden()
        XCTAssertEqual(control.value as? String, customValue)
        let before = control.value as? String
        control.tap()
        XCTAssertNotEqual(control.value as? String, before)
        control.tap()
        XCTAssertEqual(control.value as? String, before)

        for id in ["savings.friendInterval", "savings.toolRounds", "savings.knowledge",
                   "savings.media", "newChat.defaultUtilityModel", "appearance.imageUploadQuality"] {
            let picker = app.buttons[id].firstMatch
            for _ in 0..<4 where !picker.isHittable {
                let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.75, dy: 0.76))
                let end = app.coordinate(withNormalizedOffset: CGVector(dx: 0.75, dy: 0.40))
                start.press(forDuration: 0.05, thenDragTo: end)
            }
            XCTAssertTrue(picker.isHittable, "Missing setting: \(id)\n\(app.debugDescription)")
            if id == "savings.knowledge" {
                func displays(_ title: String) -> Bool {
                    picker.value as? String == title || picker.label.contains(title) || picker.staticTexts[title].exists
                }
                let original = displays("精简") ? "精简" : "标准"
                let next = original == "标准" ? "精简" : "标准"
                picker.tap()
                app.buttons[next].firstMatch.tap()
                XCTAssertTrue(displays(next), picker.debugDescription)
                picker.tap()
                app.buttons[original].firstMatch.tap()
            }
        }
        if let initial {
            for _ in 0..<6 where !preset.exists || !initial.isHittable {
                let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.75, dy: 0.35))
                let end = app.coordinate(withNormalizedOffset: CGVector(dx: 0.75, dy: 0.80))
                start.press(forDuration: 0.05, thenDragTo: end)
            }
            if !initial.isSelected { initial.tap() }
        }
    }

    private func capture(_ name: String, app: XCUIApplication) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private func visibleProviderButton(_ name: String, in app: XCUIApplication) -> XCUIElement {
        let details = app.collectionViews["provider.detail.form"]
        XCTAssertTrue(details.waitForExistence(timeout: 5), app.debugDescription)
        let button = details.buttons[name]
        for _ in 0..<12 where !button.isHittable { details.swipeUp(velocity: .slow) }
        XCTAssertTrue(button.isHittable, app.debugDescription)
        return button
    }

    func testArchivedRoundtableWithUnavailableModelsStillReads() {
        let app = launch(["-ui-test-personas", "-ui-test-model-details", "-ui-audit-stale-group-model"])
        app.openWorkspaceDrawerIfNeeded()
        let group = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "失效模型测试群")).firstMatch
        XCTAssertTrue(group.waitForExistence(timeout: 10), app.debugDescription)
        group.tap()
        XCTAssertTrue(app.staticTexts["chat.archivedRoundtable"].waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "测试群内讨论")).firstMatch.exists)
        XCTAssertFalse(app.buttons["chatComposer.model"].exists)
        XCTAssertFalse(app.buttons["chatComposer.send"].exists)
    }

    func testArchivedEmptyRoundtableDoesNotExposeTemplates() {
        let app = launch(["-ui-test-personas", "-ui-test-source-layout"])
        app.openWorkspaceDrawerIfNeeded()
        let group = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "读书小组")).firstMatch
        XCTAssertTrue(group.waitForExistence(timeout: 10), app.debugDescription)
        group.tap()
        XCTAssertTrue(app.staticTexts["chat.archivedRoundtable"].waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertFalse(app.navigationBars.buttons.matching(NSPredicate(format: "label CONTAINS %@", "读书小组")).firstMatch.exists)
        XCTAssertFalse(app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "林晓")).firstMatch.exists)
        let more = app.buttons["更多操作"].firstMatch
        XCTAssertTrue(more.isHittable, app.debugDescription)
        more.tap()
        XCTAssertTrue(app.buttons["分享与导出"].exists)
        XCTAssertFalse(app.buttons["配置圆桌群聊角色"].exists)
        capture("Empty roundtable stays archived", app: app)
    }

    func testModelInspectorShowsDirectionalMediaCapabilities() {
        let app = launch(["-ui-audit-incomplete-currency", "-ui-test-media-capabilities"])
        app.openWorkspaceSettings()
        let provider = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "币种缺失测试")).firstMatch
        XCTAssertTrue(provider.waitForExistence(timeout: 10))
        provider.tap()
        let model = visibleProviderButton("provider.inspect.legacy-pricing", in: app)
        XCTAssertTrue(model.label.contains("语音输出"))
        model.tap()
        XCTAssertTrue(app.navigationBars["模型详情与测速"].waitForExistence(timeout: 8))
        func capability(_ feature: String) -> XCUIElement {
            app.descendants(matching: .any).matching(identifier: "model.media." + feature).firstMatch
        }
        let imageOutput = capability("imageOutput")
        let audioInput = capability("audioInput")
        let audioOutput = capability("audioOutput")
        XCTAssertTrue(imageOutput.waitForExistence(timeout: 5))
        XCTAssertEqual(imageOutput.value as? String, "不支持")
        // On short landscape screens the medium sheet ends between the two audio rows.
        // Scroll the inspector itself, leaving the provider list behind it in place.
        let form = app.collectionViews.containing(.other, identifier: "model.media.imageOutput").firstMatch
        for _ in 0..<3 where !audioOutput.exists || !audioOutput.isHittable {
            XCTAssertTrue(form.exists, app.debugDescription)
            form.swipeUp(velocity: .slow)
        }
        XCTAssertTrue(audioInput.waitForExistence(timeout: 5))
        XCTAssertEqual(audioInput.value as? String, "支持")
        XCTAssertTrue(audioOutput.wait(for: \.isHittable, toEqual: true, timeout: 5))
        XCTAssertEqual(audioOutput.value as? String, "支持")
        capture("Model media capabilities", app: app)
    }

    func testTinyUsageAndMissingCurrencyAreNotShownAsZeroOrUSD() {
        let app = launch(["-ui-audit-incomplete-currency", "-ui-audit-tiny-cost"])
        let workshop = app.buttons["workspace.tab.library"]
        if workshop.isHittable { workshop.tap() }
        app.buttons["用量"].tap()
        let amount = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "USD <")).firstMatch
        XCTAssertTrue(amount.waitForExistence(timeout: 10), app.debugDescription)
        capture("Small nonzero estimate", app: app)
        let close = app.navigationBars["用量与费用账本"].buttons["完成"]
        if close.isHittable { close.tap() }
        app.openWorkspaceSettings()
        let provider = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "币种缺失测试")).firstMatch
        XCTAssertTrue(provider.waitForExistence(timeout: 10), app.debugDescription)
        provider.tap()
        let price = visibleProviderButton("legacy-pricing 的单价：单价未完整设置", in: app)
        XCTAssertGreaterThanOrEqual(price.frame.height, 44)
        capture("Incomplete currency", app: app)
    }

    func testProviderSwitchesAndCapabilitiesHaveNamesStatesAndHitTargets() throws {
        let app = launch(["-ui-test-personas", "-ui-test-model-details"])
        app.openWorkspaceSettings()
        let provider = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "本地模型")).firstMatch
        XCTAssertTrue(provider.waitForExistence(timeout: 10), app.debugDescription)
        provider.tap()
        let enabled = app.switches["provider.enabled"]
        XCTAssertTrue(enabled.waitForExistence(timeout: 10), app.debugDescription)
        XCTAssertTrue(enabled.label.contains("启用该服务商"), enabled.label)
        XCTAssertFalse(app.buttons["1x"].exists)
        let nameField = app.textFields["服务商名称"]
        XCTAssertTrue(nameField.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertEqual(nameField.value as? String, "本地模型")
        let showKey = visibleProviderButton("显示 API Key", in: app)
        XCTAssertGreaterThanOrEqual(showKey.frame.width, 44)
        XCTAssertGreaterThanOrEqual(showKey.frame.height, 44)
        showKey.tap()
        XCTAssertTrue(app.buttons["隐藏 API Key"].exists)
        var relatedIssues: [String] = []
        func auditVisibleControls() throws {
            let contentTop = app.navigationBars.firstMatch.frame.maxY
            let contentBottom = app.tabBars.firstMatch.exists ? app.tabBars.firstMatch.frame.minY : app.frame.maxY
            try app.performAccessibilityAudit(for: [.hitRegion, .contrast]) { issue in
                guard let element = issue.element, element.isHittable else { return true }
                guard element.frame.minY >= contentTop, element.frame.maxY <= contentBottom else { return true }
                let name = element.label
                if name == "启用 sample-a" || name.hasPrefix("sample-a 的") || name == "识图" || name == "思考链" || name.contains("USD 0.1/1") || name == "批量操作" {
                    relatedIssues.append("\(issue.auditType): \(issue.compactDescription) · \(name) · \(element.frame)")
                }
                return true
            }
        }
        try auditVisibleControls()
        let vision = visibleProviderButton("sample-a 的识图能力", in: app)
        let modelSwitch = app.switches["启用 sample-a"]
        XCTAssertTrue(modelSwitch.exists, app.debugDescription)
        XCTAssertEqual(vision.value as? String, "已开启")
        for item in [vision, app.buttons["sample-a 的思考能力"], app.buttons["sample-a 的单价：USD 0.1/1"]] {
            XCTAssertTrue(item.exists, app.debugDescription)
            XCTAssertGreaterThanOrEqual(item.frame.width, 44)
            XCTAssertGreaterThanOrEqual(item.frame.height, 44)
            XCTAssertLessThan(item.frame.height, 65, "A normal-size label should not be squeezed into a tall icon-only control: \(item.label)")
        }
        XCTAssertGreaterThan(vision.frame.width, 50)
        XCTAssertGreaterThan(app.buttons["sample-a 的思考能力"].frame.width, 60)
        XCTAssertGreaterThan(app.buttons["sample-a 的单价：USD 0.1/1"].frame.width, 80)
        try auditVisibleControls()
        XCTAssertTrue(relatedIssues.isEmpty, relatedIssues.joined(separator: "\n"))
        vision.tap()
        XCTAssertEqual(vision.value as? String, "已关闭")
        capture("Accessible model controls", app: app)
    }

    func testSearchEmptyStateCanBeCleared() {
        let app = launch(["-ui-test-personas", "-ui-test-model-details"])
        if app.buttons["inbox.resume"].exists { app.buttons["inbox.resume"].tap() }
        if !app.descendants(matching: .any).matching(identifier: "chatComposer.input").firstMatch.exists {
            app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "新对话")).firstMatch.tap()
        }
        app.buttons["chatComposer.model"].tap()
        let search = app.searchFields.firstMatch
        XCTAssertTrue(search.waitForExistence(timeout: 8), app.debugDescription)
        search.tap()
        search.typeText("nomatchingmodel123")
        XCTAssertTrue(app.staticTexts["没有匹配的模型"].waitForExistence(timeout: 8), app.debugDescription)
        let clear = app.buttons["清除搜索"]
        XCTAssertTrue(clear.exists, app.debugDescription)
        clear.tap()
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "sample-a")).firstMatch.waitForExistence(timeout: 8), app.debugDescription)
    }

    func testLibraryOmitsPresetsAndKeepsBookActionsIdentifiable() {
        let app = launch(["-ui-test-personas", "-ui-test-source-layout"])
        app.openWorkspaceLibrary()
        XCTAssertFalse(app.buttons["workspace.workshop.presets"].exists)
        XCTAssertFalse(app.buttons["新建助手"].exists)
        app.selectWorkshopSection("书架")
        XCTAssertTrue(app.buttons["开始阅读《山路手记》"].waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertTrue(app.buttons["开始阅读《走访笔记》"].exists)
        XCTAssertTrue(app.buttons["《山路手记》的书籍操作"].exists)
        XCTAssertTrue(app.buttons["《走访笔记》的书籍操作"].exists)
    }

    func testLegacyRoundtablePreferenceDoesNotRevealCreationAtLargeType() {
        let app = launch(["-ui-test-personas", "-iosbox.pref.moduleGroupChatEnabled", "YES", "-iosbox.pref.simpleDailyMode", "NO",
                          "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityL"])
        app.openWorkspaceLibrary()
        app.selectWorkshopSection("好友")
        XCTAssertFalse(app.buttons["friends.roundtables"].exists)
        let add = app.navigationBars.buttons["friends.addMenu"].firstMatch
        XCTAssertTrue(add.waitForExistence(timeout: 8), app.debugDescription)
        add.tap()
        XCTAssertTrue(app.buttons["新建人物档案"].exists)
        XCTAssertTrue(app.buttons["从书中创建好友"].exists)
        XCTAssertFalse(app.buttons["发起圆桌群聊"].exists)
        capture("Friend creation without retired roundtables at large type", app: app)
    }

    func testLargeTypeModelControlsStackVertically() {
        let app = launch(["-ui-test-personas", "-ui-test-model-details", "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityL"])
        app.openWorkspaceSettings()
        let provider = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "本地模型")).firstMatch
        XCTAssertTrue(provider.waitForExistence(timeout: 10), app.debugDescription)
        provider.tap()
        let vision = visibleProviderButton("sample-a 的识图能力", in: app)
        let price = app.buttons["sample-a 的单价：USD 0.1/1"]
        let reasoning = app.buttons["sample-a 的思考能力"]
        XCTAssertTrue(price.exists && reasoning.exists, app.debugDescription)
        XCTAssertGreaterThanOrEqual(vision.frame.minY, price.frame.maxY - 1)
        XCTAssertGreaterThanOrEqual(reasoning.frame.minY, vision.frame.maxY - 1)
        XCTAssertGreaterThanOrEqual(vision.frame.height, 44)
        capture("Model controls with large text", app: app)
    }
}
