import XCTest

@MainActor
final class ContinueLearningFlowTests: XCTestCase {
    func testSuggestedQuestionCanBePreviewedEditedAndResumed() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        let suggestion = "You have time to work or swim. What do you give up by swimming?"
        let original = "Name the best alternative."
        app.launchArguments = ["-ui-test-workspaces", "-ui-test-empty-workspace", "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        app.launchArguments.append("-ui-test-workspace-store=\(UUID().uuidString)")
        app.launchEnvironment["UI_TEST_STUDY_QUESTION"] = suggestion
        app.launch()
        func field(_ id: String) -> XCUIElement { app.descendants(matching: .any).matching(identifier: id).firstMatch }
        let home = app.buttons["study.home"].firstMatch
        let save = app.buttons["study.save"]
        let generate = app.buttons["study.generateQuestion"]
        let question = field("study.nextQuestion")
        let preview = app.staticTexts["study.suggestion"]
        let exercise = app.staticTexts["study.exercise"]
        XCTAssertTrue(home.waitForExistence(timeout: 10))
        home.tap()
        tapCurrentGoal(in: app)
        XCTAssertTrue(generate.waitForExistence(timeout: 5))
        XCTAssertFalse(generate.isEnabled)
        field("study.goal").tap()
        field("study.goal").typeText("Explain opportunity cost")
        question.tap()
        question.typeText(original)
        generate.tap()
        XCTAssertTrue(preview.waitForExistence(timeout: 5))
        XCTAssertEqual(preview.label, suggestion)
        XCTAssertEqual(question.value as? String, original)
        save.tap()
        XCTAssertTrue(exercise.waitForExistence(timeout: 6))
        XCTAssertEqual(exercise.label, original)

        app.buttons["study.edit"].tap()
        field("study.stickingPoint").tap()
        field("study.stickingPoint").typeText("Counting alternatives")
        generate.tap()
        let use = app.buttons["study.useSuggestion"]
        XCTAssertTrue(use.waitForExistence(timeout: 5))
        use.tap()
        XCTAssertEqual(question.value as? String, suggestion)
        question.tap()
        question.typeText("42")
        let edited = try XCTUnwrap(question.value as? String)
        XCTAssertTrue(edited.contains("42"))
        XCTAssertEqual(edited.replacingOccurrences(of: "42", with: ""), suggestion)
        save.tap()
        XCTAssertTrue(exercise.waitForExistence(timeout: 5))
        XCTAssertEqual(exercise.label, edited)
        app.terminate()
        app.launch()
        XCTAssertTrue(home.waitForExistence(timeout: 10))
        home.tap()
        tapCurrentGoal(in: app)
        XCTAssertTrue(exercise.waitForExistence(timeout: 6))
        XCTAssertEqual(exercise.label, edited)
    }

    func testPadCanStartLearningWithSidebarHidden() throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .pad)
        continueAfterFailure = false
        let originalOrientation = XCUIDevice.shared.orientation
        XCUIDevice.shared.orientation = .landscapeLeft
        addTeardownBlock { @MainActor in XCUIDevice.shared.orientation = originalOrientation }
        let app = XCUIApplication()
        app.launchArguments = ["-ui-test-workspaces", "-ui-test-empty-workspace", "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        app.launch()
        let palette = app.buttons["workspace.commandPalette"]
        XCTAssertTrue(palette.waitForExistence(timeout: 10), app.debugDescription)
        palette.tap()
        let toggle = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "切换边栏")).firstMatch
        XCTAssertTrue(toggle.waitForExistence(timeout: 5))
        toggle.tap()
        XCTAssertTrue(palette.waitForNonExistence(timeout: 6))
        let home = app.buttons["study.home"].firstMatch
        XCTAssertTrue(home.isHittable, app.debugDescription)
        home.tap()
        tapCurrentGoal(in: app)
        XCTAssertTrue(app.buttons["study.save"].waitForExistence(timeout: 5))
    }

    func testResumeGoalDifficultyQuestionAndUnsentAnswerAfterRelaunch() {
        continueAfterFailure = false
        let originalOrientation = XCUIDevice.shared.orientation
        if UIDevice.current.userInterfaceIdiom == .pad { XCUIDevice.shared.orientation = .landscapeLeft }
        addTeardownBlock { @MainActor in XCUIDevice.shared.orientation = originalOrientation }
        let app = XCUIApplication()
        app.launchArguments = ["-ui-test-workspaces", "-ui-test-empty-workspace", "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        app.launchArguments.append("-ui-test-workspace-store=\(UUID().uuidString)")
        app.launch()
        let home = app.buttons["study.home"].firstMatch
        let save = app.buttons["study.save"]
        func field(_ id: String) -> XCUIElement {
            app.descendants(matching: .any).matching(identifier: id).firstMatch
        }
        XCTAssertTrue(home.waitForExistence(timeout: 10), app.debugDescription)
        home.tap()
        tapCurrentGoal(in: app)
        XCTAssertTrue(save.waitForExistence(timeout: 5))
        XCTAssertFalse(save.isEnabled)
        let goal = "Explain opportunity cost"
        let attempt = "I get stuck comparing alternatives"
        let question = "What is the next best alternative?"
        field("study.goal").tap()
        field("study.goal").typeText(goal)
        save.tap()
        let exercise = app.staticTexts["study.exercise"]
        XCTAssertTrue(exercise.waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertTrue(exercise.label.contains(goal))
        let composer = field("chatComposer.input")
        composer.tap()
        composer.typeText(attempt)
        let edit = app.buttons["study.edit"]
        edit.tap()
        app.buttons["study.useAttempt"].tap()
        XCTAssertEqual(field("study.stickingPoint").value as? String, attempt)
        field("study.nextQuestion").tap()
        field("study.nextQuestion").typeText(question)
        save.tap()
        XCTAssertTrue(exercise.waitForExistence(timeout: 5))
        XCTAssertEqual(exercise.label, question)
        app.terminate()
        app.launch()
        let restoredHome = app.buttons.matching(NSPredicate(format: "identifier == %@ AND label CONTAINS %@ AND label CONTAINS %@",
                                                            "study.home", goal, attempt)).firstMatch
        XCTAssertTrue(restoredHome.waitForExistence(timeout: 10), app.debugDescription)
        if UIDevice.current.userInterfaceIdiom == .phone { XCTAssertFalse(app.buttons["inbox.resume"].exists) }
        restoredHome.tap()
        tapCurrentGoal(in: app)
        XCTAssertTrue(exercise.waitForExistence(timeout: 6))
        XCTAssertEqual(exercise.label, question)
        XCTAssertEqual(composer.value as? String, attempt)
    }

    func testSharedLearningHomeKeepsEnglishLessonAndGeneralGoalIndependent() throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .phone)
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-ui-test-workspaces", "-ui-test-learning-journal", "-ui-test-sample-lesson",
                               "-ui-test-unfinished-lesson", "-iosbox.pref.moduleEnglishCoachEnabled", "YES",
                               "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        app.launch()
        let home = app.buttons["study.home"].firstMatch
        XCTAssertTrue(home.waitForExistence(timeout: 10), app.debugDescription)
        home.tap()
        let english = app.buttons["study.hub.english"]
        XCTAssertTrue(english.waitForExistence(timeout: 5))
        XCTAssertTrue(english.label.contains("Bookshop conversation"), english.label)
        english.tap()
        XCTAssertTrue(app.staticTexts["Bookshop conversation"].waitForExistence(timeout: 5))
        app.navigationBars.buttons["完成"].firstMatch.tap()

        home.tap()
        tapCurrentGoal(in: app)
        let goal = app.descendants(matching: .any)["study.goal"].firstMatch
        XCTAssertTrue(goal.waitForExistence(timeout: 5))
        goal.tap()
        goal.typeText("Recall the next circuit inspection step")
        let question = app.descendants(matching: .any)["study.nextQuestion"].firstMatch
        question.tap()
        question.typeText("What should the crew verify first?")
        app.buttons["study.save"].tap()
        let exercise = app.staticTexts["study.exercise"].firstMatch
        XCTAssertTrue(exercise.waitForExistence(timeout: 6))
        XCTAssertEqual(exercise.label, "What should the crew verify first?")

        let back = app.buttons["BackButton"].firstMatch
        (back.isHittable ? back : app.navigationBars.buttons.element(boundBy: 0)).tap()
        XCTAssertTrue(home.waitForExistence(timeout: 6))
        home.tap()
        XCTAssertTrue(english.waitForExistence(timeout: 5))
        XCTAssertTrue(english.label.contains("Bookshop conversation"), english.label)
        tapCurrentGoal(in: app)
        XCTAssertTrue(exercise.waitForExistence(timeout: 6))
        XCTAssertEqual(exercise.label, "What should the crew verify first?")
    }

    private func tapCurrentGoal(in app: XCUIApplication) {
        let goal = app.buttons["study.hub.goal"].firstMatch
        XCTAssertTrue(goal.waitForExistence(timeout: 5), app.debugDescription)
        goal.tap()
    }
}
