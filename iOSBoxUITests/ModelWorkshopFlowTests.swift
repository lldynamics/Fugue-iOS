import XCTest

@MainActor final class ModelWorkshopFlowTests: XCTestCase {
    func testTogglingReviewSuggestionPreservesManualResultEdits() throws {
        #if targetEnvironment(simulator)
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-ui-test-workspaces", "-ui-test-review-revision",
                               "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        app.launch()
        app.openWorkspaceSettings()
        let settings = app.collectionViews["settings.providerList"]
        let review = settings.buttons["接力审稿"]
        for _ in 0..<8 where !review.isHittable { settings.swipeUp() }
        XCTAssertTrue(review.isHittable, app.debugDescription)
        review.tap()

        let form = app.collectionViews["modelWorkshop.form"]
        XCTAssertTrue(form.waitForExistence(timeout: 5), app.debugDescription)
        let editor = form.textViews["modelWorkshop.revisionResult"]
        for _ in 0..<6 where !editor.isHittable || editor.frame.maxY > form.frame.maxY { form.swipeUp() }
        XCTAssertTrue(editor.isHittable, app.debugDescription)
        XCTAssertEqual(editor.value as? String, "Revised opening\nBody")
        editor.coordinate(withNormalizedOffset: CGVector(dx: 0.7, dy: 0.75)).tap()
        editor.typeText("\n42")
        XCTAssertEqual(editor.value as? String, "Revised opening\nBody\n42")

        let row = form.switches["modelWorkshop.revisionToggle.0"]
        for _ in 0..<4 where !row.isHittable { form.swipeDown(velocity: .slow) }
        XCTAssertTrue(row.isHittable, app.debugDescription)
        let nested = row.switches.firstMatch
        let toggle = nested.exists ? nested : row
        XCTAssertEqual(toggle.value as? String, "1")
        toggle.tap()
        XCTAssertEqual(toggle.value as? String, "0")
        XCTAssertEqual(editor.value as? String, "Original opening\nBody\n42")
        toggle.tap()
        XCTAssertEqual(toggle.value as? String, "1")
        XCTAssertEqual(editor.value as? String, "Revised opening\nBody\n42")
        #else
        throw XCTSkip("Isolated simulator fixture")
        #endif
    }

    func testPracticeHistoryLinksOriginalSpeechAndSchedulesNextLesson() throws {
        #if targetEnvironment(simulator)
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-ui-test-workspaces", "-ui-test-voice-practice", "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        app.launch()
        if UIDevice.current.userInterfaceIdiom == .pad { app.openWorkspaceDrawerIfNeeded() }
        app.openWorkspaceLibrary()
        app.selectWorkshopSection("学习")

        // 1. Verify absorbed practice log & usage tokens in 学习日志
        app.buttons["学习日志"].tap()
        XCTAssertTrue(app.staticTexts["Bookstore practice"].waitForExistence(timeout: 6), app.debugDescription)
        let usageLine = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "输入 25 / 输出 8 tok")).firstMatch
        for _ in 0..<4 where !usageLine.exists { app.swipeUp() }
        XCTAssertTrue(usageLine.exists)
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "Yesterday I go to the bookstore.")).firstMatch.exists)

        // 2. Schedule SRS review card in 复习与记忆
        app.buttons["复习与记忆"].tap()
        let schedule = app.buttons["practice.schedule"].firstMatch
        XCTAssertTrue(schedule.waitForExistence(timeout: 5), app.debugDescription)
        schedule.tap()
        XCTAssertTrue(app.staticTexts["今日待练"].waitForExistence(timeout: 5))

        // 3. Verify scheduled card automatically appears in 自由陪练 due targets
        app.buttons["自由陪练"].tap()
        let due = app.staticTexts["Yesterday I went"]
        for _ in 0..<3 where !due.exists { app.swipeUp() }
        XCTAssertTrue(due.exists)
        #else
        throw XCTSkip("Isolated simulator fixture")
        #endif
    }

    func testSemanticShelfSearchLeadsToTheMatchingPassage() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-ui-test-workspaces", "-ui-test-source-layout", "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        app.launch()
        app.openWorkspaceLibrary()
        app.selectWorkshopSection("书架")
        app.buttons["bookshelf.semanticSearch"].tap()
        let toggle = app.switches["山路手记"]
        XCTAssertTrue(toggle.waitForExistence(timeout: 6), app.debugDescription)
        let nested = toggle.switches.firstMatch
        (nested.exists ? nested : toggle).tap()
        let field = app.textFields["用自己的话描述要找的内容"]
        field.tap()
        field.typeText("晒茶的竹匾")
        app.buttons["按意思搜索"].tap()
        let hit = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@ AND label CONTAINS %@ AND label CONTAINS %@",
                                                   "semanticSearch.result.", "山路手记", "溪边的旧路")).firstMatch
        XCTAssertTrue(hit.waitForExistence(timeout: 12), app.debugDescription)
        hit.tap()
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "identifier == %@ AND label CONTAINS %@", "reading.highlight", "晒茶的竹匾")).firstMatch.waitForExistence(timeout: 6))
    }

    func testPersonalQuestionPersistsWithoutRunningPaidModels() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-ui-test-workspaces", "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        app.launch()
        app.openWorkspaceDrawerIfNeeded()
        let chat = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "山路手记")).firstMatch
        XCTAssertTrue(chat.waitForExistence(timeout: 8), app.debugDescription)
        chat.tap()
        let sample = "作者怎样写出雨后的变化？"
        let question = app.staticTexts[sample].firstMatch
        XCTAssertTrue(question.waitForExistence(timeout: 8), app.debugDescription)
        question.press(forDuration: 1)
        app.buttons["存入盲测题库"].tap()
        let save = app.buttons["仅保存题目"]
        XCTAssertTrue(save.waitForExistence(timeout: 6))
        XCTAssertTrue(save.isEnabled)
        save.tap()
        XCTAssertTrue(app.buttons["删除这道题"].waitForExistence(timeout: 5))
        app.terminate()
        app.launch()
        app.openWorkspaceSettings()
        let entry = app.buttons["盲测题库"]
        for _ in 0..<6 where !entry.isHittable { app.swipeUp() }
        XCTAssertTrue(entry.isHittable, app.debugDescription)
        entry.tap()
        let picker = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "题目")).firstMatch
        XCTAssertTrue(picker.waitForExistence(timeout: 5))
        picker.tap()
        let saved = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", sample)).firstMatch
        XCTAssertTrue(saved.waitForExistence(timeout: 5))
    }
}
