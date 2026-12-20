import XCTest

@MainActor
final class CoachReviewConsentFlowTests: XCTestCase {
    private func openLesson() -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = [
            "-ui-test-workspaces", "-ui-test-learning-journal", "-ui-test-sample-lesson",
            "-ui-test-unfinished-lesson", "-ui-test-personas", "-iosbox.pref.moduleEnglishCoachEnabled", "YES",
            "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"
        ]
        app.launch()
        if UIDevice.current.userInterfaceIdiom == .pad { app.openWorkspaceDrawerIfNeeded() }
        app.openWorkspaceLibrary()
        app.selectWorkshopSection("学习")
        XCTAssertTrue(app.staticTexts["Bookshop conversation"].waitForExistence(timeout: 5), app.debugDescription)
        return app
    }

    private func reveal(_ button: XCUIElement, in app: XCUIApplication) {
        let lesson = app.scrollViews.containing(.staticText, identifier: "Bookshop conversation").firstMatch
        XCTAssertTrue(lesson.exists, app.debugDescription)
        // A sliver above the home indicator can be hittable while the tap
        // lands outside the lesson. Scroll until the whole action is exposed.
        let viewport = lesson.frame.intersection(app.frame).insetBy(dx: 0, dy: 8)
        for _ in 0..<12 {
            if button.exists && viewport.contains(button.frame) && button.isHittable { break }
            lesson.swipeUp()
        }
        XCTAssertTrue(button.isHittable, app.debugDescription)
        XCTAssertTrue(!button.frame.isEmpty && viewport.contains(button.frame), app.debugDescription)
    }

    private func assertArchivedPractice(in app: XCUIApplication) {
        let summary = app.staticTexts["已完成《Bookshop conversation》练习：跟读 0 句，实战开口 1 轮，独立用过 0 个目标表达。"]
        XCTAssertTrue(summary.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertTrue(app.staticTexts["Bookshop conversation"].exists)
        XCTAssertTrue(app.staticTexts["跟读 0 句 · 独立用过 0 个表达"].exists)
        XCTAssertFalse(app.navigationBars["数据与隐私确认"].exists)
    }

    func testLessonWithProgressAndModelCanArchiveLocally() {
        let app = openLesson()
        let finish = app.buttons["完成今日训练并记入学习日志"]
        reveal(finish, in: app)
        finish.tap()
        XCTAssertTrue(app.buttons["生成 AI 总结并归档"].waitForExistence(timeout: 5), app.debugDescription)
        app.buttons["仅保存到学习日志"].tap()
        assertArchivedPractice(in: app)
    }

    func testStudioCanArchivePracticeWithAIReviewOff() {
        let app = openLesson()
        let practice = app.buttons["进入情景实战"]
        reveal(practice, in: app)
        practice.tap()
        let control = app.switches["practice.aiReview"]
        XCTAssertTrue(control.waitForExistence(timeout: 5), app.debugDescription)
        let toggle = control.switches.firstMatch.exists ? control.switches.firstMatch : control
        XCTAssertEqual(toggle.value as? String, "1")
        toggle.tap()
        XCTAssertEqual(toggle.value as? String, "0")
        app.buttons["practice.finish"].tap()
        assertArchivedPractice(in: app)
    }
}
