import XCTest

@MainActor
final class ConversationStageFlowTests: XCTestCase {
    func testMarkConclusionReopenAndStartDraftWithoutSending() throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .phone)
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-ui-test-workspaces", "-ui-test-personas", "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        app.launch()
        app.openWorkspaceDrawerIfNeeded()
        let book = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "山路手记")).firstMatch
        XCTAssertTrue(book.waitForExistence(timeout: 7))
        book.tap()
        let more = app.buttons["reply.more"].firstMatch
        XCTAssertTrue(more.waitForExistence(timeout: 7))
        more.tap()
        app.buttons["reply.organize"].tap()
        // An expanded UIKit submenu exposes its visible labels without the SwiftUI identifiers.
        let mark = app.buttons["标记为阶段结论"].firstMatch
        XCTAssertTrue(mark.waitForExistence(timeout: 5))
        mark.tap()
        let save = app.buttons["stage.save"]
        XCTAssertTrue(save.waitForExistence(timeout: 5))
        XCTAssertTrue(save.isEnabled)
        save.tap()
        XCTAssertTrue(save.waitForNonExistence(timeout: 5))
        app.buttons["更多操作"].firstMatch.tap()
        app.buttons["chat.stageSummary"].firstMatch.tap()
        XCTAssertTrue(app.buttons["stage.history"].firstMatch.waitForExistence(timeout: 5))
        let create = app.buttons["stage.draft"].firstMatch
        XCTAssertTrue(create.waitForExistence(timeout: 5))
        if !create.isHittable { app.swipeUp() }
        create.tap()
        XCTAssertTrue(create.waitForNonExistence(timeout: 5))
        let input = app.descendants(matching: .any).matching(identifier: "chatComposer.input").firstMatch
        XCTAssertTrue(input.waitForExistence(timeout: 7))
        XCTAssertTrue((input.value as? String)?.contains("已确认结论") == true, app.debugDescription)
        XCTAssertFalse(more.exists)
    }
}
