import XCTest

@MainActor
final class LearningProgressFlowTests: XCTestCase {
    func testCreateSecondGoalRateAndResumeFirstDraft() throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .phone)
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-ui-test-workspaces", "-ui-test-empty-workspace", "-ui-test-workspace-store=\(UUID().uuidString)",
                               "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        app.launch()
        let home = app.buttons["study.home"].firstMatch
        let input = app.descendants(matching: .any).matching(identifier: "chatComposer.input").firstMatch
        func create(_ name: String, entry: String) {
            XCTAssertTrue(home.waitForExistence(timeout: 9))
            home.tap()
            let add = app.buttons[entry].firstMatch
            XCTAssertTrue(add.waitForExistence(timeout: 6))
            add.tap()
            let field = app.descendants(matching: .any).matching(identifier: "study.goal").firstMatch
            XCTAssertTrue(field.waitForExistence(timeout: 6))
            field.tap()
            field.typeText(name)
            app.buttons["study.save"].firstMatch.tap()
            XCTAssertTrue(app.staticTexts["study.exercise"].firstMatch.waitForExistence(timeout: 6))
            XCTAssertTrue(app.staticTexts["study.exercise"].firstMatch.label.contains(name))
        }
        func goBack() {
            let back = app.buttons["BackButton"].firstMatch
            (back.isHittable ? back : app.navigationBars.buttons.element(boundBy: 0)).tap()
        }

        create("Inspect rivers", entry: "study.hub.goal")
        input.tap()
        input.typeText("A line of wet sand")
        goBack()
        create("Classify clouds", entry: "study.hub.add")
        app.buttons["study.review"].firstMatch.tap()
        let grade = app.buttons["study.grade"].firstMatch
        XCTAssertTrue(grade.waitForExistence(timeout: 6))
        grade.tap()
        let hinted = app.buttons["study.grade.withHint"].firstMatch
        XCTAssertTrue(hinted.waitForExistence(timeout: 5), app.debugDescription)
        hinted.tap()
        let totals = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "需要提示 1 次")).firstMatch
        XCTAssertTrue(totals.waitForExistence(timeout: 5), app.debugDescription)
        app.navigationBars["练习与复习"].buttons["完成"].firstMatch.tap()
        XCTAssertTrue(app.buttons["study.review"].firstMatch.waitForExistence(timeout: 6))
        goBack()
        XCTAssertTrue(home.waitForExistence(timeout: 6))
        XCTAssertTrue(app.buttons["inbox.allDrafts"].waitForExistence(timeout: 6))
        home.tap()
        let first = app.buttons.matching(NSPredicate(
            format: "identifier BEGINSWITH %@ AND label CONTAINS %@", "study.hub.goal", "Inspect rivers"
        )).firstMatch
        XCTAssertTrue(first.waitForExistence(timeout: 6), app.debugDescription)
        first.tap()
        XCTAssertTrue(input.waitForExistence(timeout: 6))
        XCTAssertEqual(input.value as? String, "A line of wet sand")
    }

    func testReplyOpensShadowingAndReviewAndSeedsEditableGoal() throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .phone)
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-ui-test-workspaces", "-ui-test-personas", "-ui-test-learning-journal",
                               "-ui-test-material-practice", "-iosbox.pref.moduleEnglishCoachEnabled", "YES",
                               "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        app.launch()
        app.openWorkspaceDrawerIfNeeded()
        let book = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "山路手记")).firstMatch
        XCTAssertTrue(book.waitForExistence(timeout: 7))
        book.tap()
        func tap(_ id: String) {
            let button = app.buttons[id].firstMatch
            XCTAssertTrue(button.waitForExistence(timeout: 6), app.debugDescription)
            if !button.isHittable { app.swipeUp() }
            button.tap()
        }
        tap("reply.more")
        tap("reply.organize")
        tap("用这段练习")
        let text = app.descendants(matching: .any).matching(identifier: "study.material.text").firstMatch
        XCTAssertTrue(text.waitForExistence(timeout: 6))
        XCTAssertEqual(text.value as? String, "I will keep you posted.")
        tap("study.material.shadow")
        let shadow = app.navigationBars["跟读这句话"].firstMatch
        XCTAssertTrue(shadow.waitForExistence(timeout: 6))
        XCTAssertTrue(app.buttons["慢读"].firstMatch.exists)
        shadow.buttons["完成"].firstMatch.tap()
        tap("study.material.review")
        XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "study.material.reviewed")
            .firstMatch.waitForExistence(timeout: 6))
        tap("study.material.goal")
        let material = app.descendants(matching: .any).matching(identifier: "study.material").firstMatch
        XCTAssertTrue(material.waitForExistence(timeout: 6))
        XCTAssertEqual(material.value as? String, "I will keep you posted.")
        tap("study.save")
        XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "study.material.saved")
            .firstMatch.waitForExistence(timeout: 6))
    }
}
