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
        entry.tap()
        let field = app.textFields["library.saved.search"].firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.tap()
        field.typeText("BRIDGEQA17")
        XCTAssertEqual(field.value as? String, "BRIDGEQA17")
        let savedList = app.descendants(matching: .any).matching(identifier: "library.saved.list").firstMatch
        let marker = savedList.staticTexts["BRIDGEQA17｜只引用这一条收藏。"]
        XCTAssertTrue(marker.waitForExistence(timeout: 5))
        XCTAssertTrue(savedList.staticTexts["摘录测试｜原文保留在书架。"].waitForNonExistence(timeout: 5))
        let source = savedList.buttons["library.saved.source"].firstMatch
        XCTAssertTrue(source.isHittable)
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
        quote.tap()
        let draftQuote = app.staticTexts["chatComposer.quote"].firstMatch
        XCTAssertTrue(draftQuote.waitForExistence(timeout: 7), app.debugDescription)
        XCTAssertTrue(draftQuote.label.contains("只引用这一条收藏"))
        XCTAssertFalse(app.staticTexts["BRIDGEQA17｜只引用这一条收藏。"].exists)
        XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "chatComposer.input").firstMatch.exists)
    }
}
