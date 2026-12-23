import XCTest

@MainActor
final class DeepReadingFlowTests: XCTestCase {
    private func launch(_ arguments: [String] = []) throws -> XCUIApplication {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .phone)
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-ui-test-workspaces", "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"] + arguments
        app.launch()
        return app
    }

    func testSelectedPassagePreparesFocusedQuestionWithoutSending() throws {
        let app = try launch()
        app.openWorkspaceDrawerIfNeeded()
        let chat = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "山路手记")).firstMatch
        XCTAssertTrue(chat.waitForExistence(timeout: 8), app.debugDescription)
        chat.tap()
        let source = app.buttons["reading.citation.1"]
        XCTAssertTrue(source.waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertTrue(source.label.contains("正文已引用"), source.label)
        let open = app.buttons["reading.open"]
        if open.exists { open.tap() }
        let paragraph = app.staticTexts["reading.paragraph.0"]
        XCTAssertTrue(paragraph.waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertTrue(app.buttons["reading.guide"].exists)
        let offset = CGVector(dx: 0.13, dy: 0.5)
        app.pressForContextMenu(paragraph, horizontalFraction: offset.dx) {
            paragraph.coordinate(withNormalizedOffset: offset).press(forDuration: 1)
        }
        let selectText = app.buttons["选择文本"]
        XCTAssertTrue(selectText.waitForExistence(timeout: 5), app.debugDescription)
        app.tapContextMenuItem(selectText)
        let text = app.textViews["reading.selectText"]
        XCTAssertTrue(text.waitForExistence(timeout: 6), app.debugDescription)
        let menu = app.buttons["reading.selectionMenu"]
        XCTAssertFalse(menu.isEnabled)
        text.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: 36, dy: 25)).press(forDuration: 1)
        XCTAssertTrue(menu.wait(for: \.isEnabled, toEqual: true, timeout: 5), app.debugDescription)
        menu.tap()
        let deepRead = app.buttons["深度阅读"]
        XCTAssertTrue(deepRead.waitForExistence(timeout: 5), app.debugDescription)
        deepRead.tap()
        let focused = app.switches["reading.focused"]
        XCTAssertTrue(focused.waitForExistence(timeout: 5), app.debugDescription)
        let toggle = focused.switches.firstMatch
        (toggle.exists ? toggle : focused).tap()
        let prepare = app.buttons["reading.prepareDraft"]
        XCTAssertTrue(prepare.wait(for: \.isEnabled, toEqual: true, timeout: 5), app.debugDescription)
        XCTAssertEqual(prepare.label, "加入草稿")
        prepare.tap()
        let quote = app.staticTexts["chatComposer.quote"]
        XCTAssertTrue(quote.waitForExistence(timeout: 8), app.debugDescription)
        let input = app.descendants(matching: .any).matching(identifier: "chatComposer.input").firstMatch
        let prompt = try XCTUnwrap(input.value as? String)
        XCTAssertTrue(prompt.contains("仅根据我选中的原文回答"), prompt)
        XCTAssertFalse(app.scrollViews["chat.timeline"].staticTexts[prompt].exists)
    }

    func testCompareTwoBooksLocallyAndDraftQuestionWithBothExcerpts() throws {
        let app = try launch(["-ui-test-source-layout"])
        app.openWorkspaceLibrary()
        app.selectWorkshopSection("书架")
        app.buttons["用一组资料新建对话"].tap()
        let first = app.buttons["山路手记"]
        XCTAssertTrue(first.waitForExistence(timeout: 6), app.debugDescription)
        first.tap()
        app.buttons["走访笔记"].tap()
        let compare = app.descendants(matching: .any).matching(identifier: "library.compareDocuments").firstMatch
        XCTAssertTrue(compare.waitForExistence(timeout: 5), app.debugDescription)
        compare.tap()
        let summary = app.staticTexts["comparison.summary"]
        XCTAssertTrue(summary.waitForExistence(timeout: 6), app.debugDescription)
        XCTAssertTrue(summary.label.contains("修改 1"), summary.label)
        app.buttons["comparison.swap"].tap()
        let prepare = app.buttons["comparison.draft.0"]
        for _ in 0..<3 where !prepare.isHittable { app.swipeUp() }
        XCTAssertTrue(prepare.isHittable, app.debugDescription)
        prepare.tap()
        let quotes = app.buttons["chatComposer.quotes"]
        XCTAssertTrue(quotes.waitForExistence(timeout: 8), app.debugDescription)
        let input = app.descendants(matching: .any).matching(identifier: "chatComposer.input").firstMatch
        XCTAssertTrue((input.value as? String)?.contains("第一段是旧版") == true)
    }

    func testCurrentVersionCheckOffersEditableFollowUp() throws {
        let app = try launch(["-ui-test-reading-check"])
        app.openWorkspaceDrawerIfNeeded()
        let chat = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "山路手记")).firstMatch
        XCTAssertTrue(chat.waitForExistence(timeout: 8))
        chat.tap()
        let records = app.buttons["reply.claimRecords"]
        XCTAssertTrue(records.waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertTrue(records.label.contains("材料不足 1"), records.label)
        records.tap()
        let followUp = app.buttons["reply.reviseFromCheck"]
        XCTAssertTrue(followUp.waitForExistence(timeout: 6), app.debugDescription)
        for _ in 0..<2 where !followUp.isHittable { app.swipeUp() }
        followUp.tap()
        XCTAssertTrue(followUp.waitForNonExistence(timeout: 6), app.debugDescription)
        let input = app.descendants(matching: .any).matching(identifier: "chatComposer.input").firstMatch
        let prompt = try XCTUnwrap(input.value as? String)
        XCTAssertTrue(prompt.contains("草倒向同一侧"), prompt)
        XCTAssertTrue(prompt.contains("茶叶的品种"), prompt)
        XCTAssertFalse(app.scrollViews["chat.timeline"].staticTexts[prompt].exists)
    }
}
