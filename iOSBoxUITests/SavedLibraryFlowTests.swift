import XCTest

@MainActor
final class SavedLibraryFlowTests: XCTestCase {
    private func captureLibraryScreen(_ name: String) {
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }

    private func openPassage(in app: XCUIApplication) {
        let hit = app.buttons.matching(NSPredicate(format: "label CONTAINS %@ AND label CONTAINS %@",
                                                   "山路手记", "溪边的旧路")).firstMatch
        XCTAssertTrue(hit.waitForExistence(timeout: 10), app.debugDescription)
        captureLibraryScreen("Library local search")
        hit.tap()
        let match = app.staticTexts.matching(NSPredicate(
            format: "identifier == %@ AND label CONTAINS %@", "reading.highlight", "晒茶的竹匾"
        )).firstMatch
        XCTAssertTrue(match.waitForExistence(timeout: 6), app.debugDescription)
        XCTAssertTrue(app.navigationBars["山路手记"].buttons["关闭"].wait(for: \.isHittable, toEqual: true, timeout: 5))
        captureLibraryScreen("Library highlighted passage")
    }

    private func openLibraryBookHit() -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-ui-test-workspaces", "-ui-test-source-layout", "-ui-test-saved-library",
                               "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        app.launch()
        app.openWorkspaceLibrary()
        let search = app.buttons["library.search"]
        XCTAssertTrue(search.waitForExistence(timeout: 7))
        search.tap()
        let field = app.textFields["library.saved.search"]
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.tap()
        field.typeText("晒茶的竹匾")
        openPassage(in: app)
        return app
    }

    func testLibraryBookHitQuotesIntoUnsentDraft() {
        let app = openLibraryBookHit()
        app.buttons["reading.quote"].tap()
        let destination = app.buttons["在新对话中提问"]
        XCTAssertTrue(destination.waitForExistence(timeout: 6), app.debugDescription)
        captureLibraryScreen("Library quote destination")
        destination.tap()
        let quote = app.staticTexts["chatComposer.quote"]
        XCTAssertTrue(quote.waitForExistence(timeout: 8), app.debugDescription)
        for part in ["山路手记", "溪边的旧路", "晒茶的竹匾"] {
            XCTAssertTrue(quote.label.contains(part), quote.label)
        }
        XCTAssertTrue(app.buttons["chatComposer.quote.source"].isHittable)
        XCTAssertTrue(app.navigationBars["搜索资料库"].waitForNonExistence(timeout: 5))
        captureLibraryScreen("Library quoted draft")
    }

    func testLibrarySearchKeepsQueryAcrossScopesAndReturnsToLibrary() {
        let app = openLibraryBookHit()
        let field = app.textFields["library.saved.search"]
        // A second visit must work with the same results after the book's reading position changes.
        for visit in 1...2 {
            if visit == 2 { openPassage(in: app) }
            app.navigationBars["山路手记"].buttons["关闭"].tap()
            XCTAssertTrue(field.wait(for: \.isHittable, toEqual: true, timeout: 5))
            XCTAssertEqual(field.value as? String, "晒茶的竹匾")
        }
        captureLibraryScreen("Library restored query")
        app.buttons["清除搜索"].tap()
        field.tap()
        field.typeText("BRIDGEQA17")
        let scope = app.segmentedControls["library.search.scope"]
        scope.buttons["已保存"].tap()
        XCTAssertTrue(app.buttons["library.saved.source"].firstMatch.waitForExistence(timeout: 6))
        XCTAssertEqual(field.value as? String, "BRIDGEQA17")
        scope.buttons["对话"].tap()
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "只引用这一条收藏"))
            .firstMatch.waitForExistence(timeout: 10), app.debugDescription)
        XCTAssertEqual(field.value as? String, "BRIDGEQA17")
        app.navigationBars["搜索资料库"].buttons["关闭"].tap()
        XCTAssertTrue(app.buttons["library.saved.open"].wait(for: \.isHittable, toEqual: true, timeout: 6))
    }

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
        let completeQuery = NSPredicate(format: "value == %@", "BRIDGEQA17")
        wait(for: [XCTNSPredicateExpectation(predicate: completeQuery, object: field)], timeout: 5)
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
