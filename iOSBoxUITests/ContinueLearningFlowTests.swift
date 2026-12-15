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
        let goal = field("study.goal")
        goal.tap()
        goal.typeText("Explain opportunity cost")
        XCTAssertEqual(goal.value as? String, "Explain opportunity cost")
        focusQuestion(question, in: app)
        question.typeText(original)
        XCTAssertEqual(question.value as? String, original)
        XCTAssertEqual(goal.value as? String, "Explain opportunity cost")
        tapFormButton(generate, in: app)
        XCTAssertTrue(preview.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertEqual(preview.label, suggestion)
        XCTAssertEqual(question.value as? String, original)
        tapFormButton(save, in: app)
        XCTAssertTrue(exercise.waitForExistence(timeout: 6))
        XCTAssertEqual(exercise.label, original)

        app.buttons["study.edit"].tap()
        field("study.stickingPoint").tap()
        field("study.stickingPoint").typeText("Counting alternatives")
        XCTAssertEqual(field("study.stickingPoint").value as? String, "Counting alternatives")
        tapFormButton(generate, in: app)
        let use = app.buttons["study.useSuggestion"]
        XCTAssertTrue(use.waitForExistence(timeout: 5), app.debugDescription)
        use.tap()
        XCTAssertEqual(question.value as? String, suggestion)
        focusQuestion(question, in: app)
        question.typeText("42")
        let edited = try XCTUnwrap(question.value as? String)
        XCTAssertTrue(edited.contains("42"))
        XCTAssertEqual(edited.replacingOccurrences(of: "42", with: ""), suggestion)
        tapFormButton(save, in: app)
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
        tapFormButton(save, in: app)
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
        focusQuestion(field("study.nextQuestion"), in: app)
        field("study.nextQuestion").typeText(question)
        tapFormButton(save, in: app)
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
        focusQuestion(question, in: app)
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

    private func tapFormButton(_ button: XCUIElement, in app: XCUIApplication) {
        // In landscape on iPad mini the software keyboard covers the question row.
        // End editing before acting on the sheet, including with an attached keyboard.
        if UIDevice.current.userInterfaceIdiom == .pad {
            let keyboard = app.keyboards.firstMatch
            if keyboard.waitForExistence(timeout: 2) {
                let finish = app.buttons["study.finishEditing"]
                let hide = keyboard.buttons.matching(NSPredicate(
                    format: "label IN %@", ["隐藏键盘", "Hide Keyboard", "Dismiss Keyboard"]
                )).firstMatch
                if finish.isHittable { finish.tap() }
                else if hide.isHittable { hide.tap() }
                XCTAssertTrue(keyboard.waitForNonExistence(timeout: 5), app.debugDescription)
            }
            // A hardware keyboard's accessory bar may cover a row without exposing
            // a software keyboard. Scroll only the editor, not the conversation behind it.
            let form = app.collectionViews.containing(.textField, identifier: "study.goal").firstMatch
            if !button.isHittable && form.exists { form.swipeUp() }
        }
        // The sheet moves with the keyboard. Submit only once at the settled position.
        var lastFrame: CGRect?
        let settled = NSPredicate { _, _ in
            guard button.isHittable, button.isEnabled else { lastFrame = nil; return false }
            let frame = button.frame
            defer { lastFrame = frame }
            return !frame.isEmpty && frame == lastFrame
        }
        let ready = XCTNSPredicateExpectation(predicate: settled, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 8), .completed, app.debugDescription)
        button.tap()
    }

    private func focusQuestion(_ question: XCUIElement, in app: XCUIApplication) {
        question.tap()
        guard UIDevice.current.userInterfaceIdiom == .pad else { return }
        // An iPad sheet can leave keyboard focus on the previous field after the tap.
        // XCTest retries typing, not focusing. Only retry the tap, before sending any text.
        let focused = app.textFields.matching(NSPredicate(
            format: "identifier == %@ AND hasKeyboardFocus == YES", "study.nextQuestion"
        )).firstMatch
        if !focused.waitForExistence(timeout: 2) {
            XCTAssertTrue(question.wait(for: \.isHittable, toEqual: true, timeout: 5), app.debugDescription)
            question.tap()
            XCTAssertTrue(focused.waitForExistence(timeout: 5), app.debugDescription)
        }
    }

    private func tapCurrentGoal(in app: XCUIApplication) {
        let goal = app.buttons["study.hub.goal"].firstMatch
        XCTAssertTrue(goal.waitForExistence(timeout: 5), app.debugDescription)
        goal.tap()
    }
}
