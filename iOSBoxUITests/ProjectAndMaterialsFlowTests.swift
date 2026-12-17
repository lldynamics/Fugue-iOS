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

    func testDocumentSavedFromLibraryCanBeReopened() {
        let app = openLibrary()
        tap("library.documents", in: app)
        tap("documents.new", in: app)
        let title = app.textFields["documents.title"].firstMatch
        let body = app.textViews["documents.body"].firstMatch
        XCTAssertTrue(title.waitForExistence(timeout: 8))
        title.tap()
        title.typeText("Report451")
        let titleReady = NSPredicate(format: "value == %@", "Report451")
        wait(for: [XCTNSPredicateExpectation(predicate: titleReady, object: title)], timeout: 5)
        XCTAssertTrue(body.waitForExistence(timeout: 6))
        waitForSettledKeyboard(in: app, nextTo: body)
        // A floating iPad keyboard may cover the middle of the text editor.
        let insertionPoint = body.coordinate(withNormalizedOffset: CGVector(dx: 0.1, dy: 0.08))
        XCTAssertFalse(app.keyboards.firstMatch.frame.contains(insertionPoint.screenPoint))
        insertionPoint.tap()
        // Moving focus from the title to the editor can resize the sheet a second time.
        if UIDevice.current.userInterfaceIdiom == .pad {
            waitForSettledKeyboard(in: app, nextTo: body)
        }
        body.typeText("Draft123")
        let draftReady = NSPredicate(format: "value == %@", "Draft123")
        wait(for: [XCTNSPredicateExpectation(predicate: draftReady, object: body)], timeout: 5)
        XCTAssertEqual(body.value as? String, "Draft123")
        let save = app.buttons["documents.save"].firstMatch
        waitForSettledKeyboard(in: app, nextTo: save)
        tap("documents.save", in: app)
        XCTAssertTrue(save.wait(for: \.isEnabled, toEqual: false, timeout: 5))
        tap("documents.close", in: app)
        let row = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Report451")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 6), app.debugDescription)
        row.tap()
        XCTAssertTrue(body.waitForExistence(timeout: 6))
        XCTAssertEqual(body.value as? String, "Draft123")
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
