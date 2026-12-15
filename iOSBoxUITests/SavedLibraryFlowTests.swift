import XCTest

@MainActor
final class SavedLibraryFlowTests: XCTestCase {
    func testSearchOpenOriginalThenQuoteToNewDraftWithoutSending() throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .phone || UIDevice.current.userInterfaceIdiom == .pad)
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-ui-test-workspaces", "-ui-test-source-layout", "-ui-test-saved-library",
                               "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        app.launch()
        app.openWorkspaceLibrary()
        let entry = app.buttons["library.saved.open"]
        XCTAssertTrue(entry.waitForExistence(timeout: 7))
        if UIDevice.current.userInterfaceIdiom == .phone {
            XCTAssertTrue(app.buttons["workspace.workshop.books"].label.contains("本"))
        }
        let semantic = app.descendants(matching: .any).matching(identifier: "library.tile.semantic").firstMatch
        XCTAssertTrue(semantic.label.contains("书架语义检索"))
        XCTAssertFalse(semantic.label.contains(where: \.isNumber))
        XCTAssertTrue(app.buttons["library.tile.notes"].label.contains("阅读笔记"))
        XCTAssertTrue(app.buttons["library.tile.bookmarks"].label.contains("对话收藏"))
        entry.tap()
        let field = app.textFields["library.saved.search"].firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        let initialItem = app.buttons["library.saved.source"].firstMatch
        XCTAssertTrue(initialItem.waitForExistence(timeout: 5))
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "Saved sources"
        shot.lifetime = .keepAlways
        add(shot)
        field.tap()
        field.typeText("BRIDGEQA17")
        XCTAssertEqual(field.value as? String, "BRIDGEQA17")
        let savedList = app.descendants(matching: .any).matching(identifier: "library.saved.list").firstMatch
        let marker = savedList.staticTexts["BRIDGEQA17｜只引用这一条收藏。"]
        XCTAssertTrue(marker.waitForExistence(timeout: 5))
        XCTAssertTrue(savedList.staticTexts["摘录测试｜原文保留在书架。"].waitForNonExistence(timeout: 5))
        let source = savedList.buttons["library.saved.source"].firstMatch
        XCTAssertTrue(source.isHittable)
        XCTAssertTrue(source.label.contains("对话收藏"))
        XCTAssertTrue(source.label.contains("山路手记"))
        source.tap()
        let sourceMessage = app.descendants(matching: .any).matching(NSPredicate(
            format: "label CONTAINS %@ OR (identifier == %@ AND value CONTAINS %@)",
            "只引用这一条收藏", "reply.paragraph", "只引用这一条收藏"
        )).firstMatch
        XCTAssertTrue(app.navigationBars["已保存资料"].waitForNonExistence(timeout: 6))
        XCTAssertTrue(sourceMessage.waitForExistence(timeout: 7), app.debugDescription)

        app.terminate()
        app.launch()
        app.openWorkspaceLibrary()
        XCTAssertTrue(entry.waitForExistence(timeout: 6))
        entry.tap()
        let quoteField = app.textFields["library.saved.search"].firstMatch
        XCTAssertTrue(quoteField.waitForExistence(timeout: 6))
        quoteField.tap()
        quoteField.typeText("BRIDGEQA17")
        XCTAssertTrue(savedList.staticTexts["摘录测试｜原文保留在书架。"].waitForNonExistence(timeout: 5))
        let quote = savedList.buttons["library.saved.quote"].firstMatch
        XCTAssertTrue(quote.waitForExistence(timeout: 6), app.debugDescription)
        XCTAssertTrue(quote.label.contains("对话收藏"))
        XCTAssertTrue(quote.label.contains("山路手记"))
        quote.tap()
        let draftQuote = app.staticTexts["chatComposer.quote"].firstMatch
        XCTAssertTrue(draftQuote.waitForExistence(timeout: 7), app.debugDescription)
        XCTAssertTrue(draftQuote.label.contains("只引用这一条收藏"))
        XCTAssertTrue(app.navigationBars["已保存资料"].waitForNonExistence(timeout: 6))
        // iPad may keep the original library/sidebar text visible outside the new conversation.
        let timeline = app.scrollViews["chat.timeline"]
        XCTAssertFalse(timeline.staticTexts["BRIDGEQA17｜只引用这一条收藏。"].exists, app.debugDescription)
        XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "chatComposer.input").firstMatch.exists)
        let quoteSource = app.buttons["chatComposer.quote.source"]
        XCTAssertTrue(quoteSource.waitForExistence(timeout: 5))
        quoteSource.tap()
        XCTAssertTrue(draftQuote.waitForNonExistence(timeout: 7), app.debugDescription)
        XCTAssertTrue(sourceMessage.waitForExistence(timeout: 7), app.debugDescription)
    }

    func testAttachmentBookmarkSearchHasSourceButNoTextQuote() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-ui-test-workspaces", "-ui-test-source-layout", "-ui-test-saved-library",
                               "-ui-test-saved-attachments", "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        app.launch()
        app.openWorkspaceLibrary()
        let entry = app.buttons["library.saved.open"]
        XCTAssertTrue(entry.waitForExistence(timeout: 7))
        entry.tap()
        let field = app.textFields["library.saved.search"].firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.tap()
        field.typeText("ATTACHMENTQA17 pdf")
        let list = app.descendants(matching: .any).matching(identifier: "library.saved.list").firstMatch
        XCTAssertTrue(list.staticTexts["ATTACHMENTQA17.pdf · application/pdf"].waitForExistence(timeout: 5))
        XCTAssertFalse(list.buttons["library.saved.quote"].exists)
        let multiple = app.buttons["library.saved.multiple"]
        multiple.tap()
        XCTAssertTrue(list.staticTexts["这条收藏只有附件，请查看出处。"].waitForExistence(timeout: 5))
        XCTAssertTrue(list.staticTexts["ATTACHMENTQA17.pdf · application/pdf"].exists)
        XCTAssertFalse(list.buttons["library.saved.select"].exists)
        multiple.tap()
        let source = list.buttons["library.saved.source"].firstMatch
        XCTAssertTrue(source.waitForExistence(timeout: 5))
        XCTAssertTrue(source.isHittable)
        source.tap()
        XCTAssertTrue(app.navigationBars["已保存资料"].waitForNonExistence(timeout: 6))
        XCTAssertTrue(app.staticTexts["ATTACHMENTQA17.pdf"].firstMatch.waitForExistence(timeout: 7), app.debugDescription)
    }
}
