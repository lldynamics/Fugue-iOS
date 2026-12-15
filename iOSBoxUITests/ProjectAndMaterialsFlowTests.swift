import XCTest

@MainActor
final class ProjectAndMaterialsFlowTests: XCTestCase {
    private func openLibrary() -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-ui-test-workspaces", "-ui-test-source-layout", "-ui-test-saved-library",
                               "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        app.launch()
        app.openWorkspaceLibrary()
        return app
    }

    private func tap(_ id: String, in app: XCUIApplication) {
        let button = app.buttons[id].firstMatch
        XCTAssertTrue(button.waitForExistence(timeout: 9), app.debugDescription)
        button.tap()
    }

    func testLibraryOpensLearningWithoutStartingANewGoal() {
        let app = openLibrary()
        tap("library.learning", in: app)
        XCTAssertTrue(app.buttons["study.hub.goal"].firstMatch.waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertFalse(app.descendants(matching: .any)["chatComposer.input"].firstMatch.isHittable)
    }

    func testCombineSavedItemsEditAndLimitHistory() {
        let app = openLibrary()
        tap("library.saved.open", in: app)
        tap("library.saved.multiple", in: app)
        let rows = app.buttons.matching(identifier: "library.saved.select")
        XCTAssertTrue(rows.element(boundBy: 1).waitForExistence(timeout: 7), app.debugDescription)
        rows.element(boundBy: 0).tap()
        rows.element(boundBy: 1).tap()
        tap("library.saved.compose", in: app)
        tap("chatComposer.quotes", in: app)
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "BRIDGEQA17")).firstMatch.waitForExistence(timeout: 5))
        tap("materials.apply", in: app)
        let input = app.descendants(matching: .any).matching(identifier: "chatComposer.input").firstMatch
        XCTAssertTrue(input.waitForExistence(timeout: 7))
        input.tap()
        input.typeText("Compare")
        tap("chatComposer.context", in: app)
        tap("context.question", in: app)
        tap("context.apply", in: app)
        XCTAssertTrue(app.buttons["chatComposer.quotes"].waitForExistence(timeout: 5))
        XCTAssertTrue((input.value as? String)?.contains("Compare") == true)
    }

    func testCreateProjectAndOpenSecondConversation() throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .phone)
        let app = openLibrary()
        tap("library.projects", in: app)
        tap("project.create", in: app)
        let name = app.textFields["project.name"].firstMatch
        XCTAssertTrue(name.waitForExistence(timeout: 6))
        name.tap()
        name.typeText("Report 27")
        tap("project.save", in: app)
        let input = app.descendants(matching: .any).matching(identifier: "chatComposer.input").firstMatch
        XCTAssertTrue(input.waitForExistence(timeout: 8), app.debugDescription)
        let back = app.buttons["BackButton"].firstMatch
        (back.isHittable ? back : app.navigationBars.buttons.element(boundBy: 0)).tap()
        app.openWorkspaceLibrary()
        tap("library.projects", in: app)
        let row = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Report 27")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 6), app.debugDescription)
        row.tap()
        tap("project.startChat", in: app)
        XCTAssertTrue(input.waitForExistence(timeout: 8))
    }
}
