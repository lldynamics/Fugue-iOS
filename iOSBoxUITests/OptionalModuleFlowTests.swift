import XCTest

@MainActor
final class OptionalModuleFlowTests: XCTestCase {
    private func openJournalWithModuleDisabled(_ arguments: [String] = []) -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-ui-test-workspaces", "-ui-test-learning-journal",
                               "-iosbox.pref.moduleEnglishCoachEnabled", "NO",
                               "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"] + arguments
        app.launch()
        if UIDevice.current.userInterfaceIdiom == .pad { app.openWorkspaceDrawerIfNeeded() }
        app.openWorkspaceLibrary()
        let manage = app.buttons["library.optionalModules"]
        for _ in 0..<3 where !manage.isHittable { app.swipeUp() }
        manage.tap()
        XCTAssertEqual(app.switches["optionalModules.english"].value as? String, "0")
        app.buttons["学习日志"].tap()
        return app
    }

    func testDisabledEnglishModuleStillOpensItsExistingJournal() {
        let app = openJournalWithModuleDisabled()
        XCTAssertTrue(app.staticTexts["Archived lesson"].waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertTrue(app.staticTexts["跟读 2 句 · 独立用过 1 个表达"].exists)
        XCTAssertTrue(app.staticTexts["本课见过"].exists)
        XCTAssertEqual(app.buttons.matching(NSPredicate(format: "label == %@", "keep you posted")).count, 1)
        XCTAssertEqual(app.buttons.matching(NSPredicate(format: "label == %@", "follow up on")).count, 2)
    }

    func testUnreadableJournalOpensRecoveryAndCanRetry() {
        let app = openJournalWithModuleDisabled(["-ui-test-unreadable-journal"])
        let retry = app.buttons["重试"]
        XCTAssertTrue(retry.waitForExistence(timeout: 5), app.debugDescription)
        retry.tap()
        XCTAssertTrue(app.buttons["导出原文件"].exists)
        XCTAssertTrue(app.buttons["另存原文件并重新建档"].exists)
    }

    func testSampleLessonCanFinishWithThreeSeenAndZeroUsed() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-ui-test-workspaces", "-ui-test-learning-journal", "-ui-test-sample-lesson",
                               "-iosbox.pref.moduleEnglishCoachEnabled", "YES",
                               "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        app.launch()
        if UIDevice.current.userInterfaceIdiom == .pad { app.openWorkspaceDrawerIfNeeded() }
        app.openWorkspaceLibrary()
        app.selectWorkshopSection("学习")
        let finish = app.buttons["完成今日训练并记入学习日志"]
        for _ in 0..<12 where !finish.isHittable { app.swipeUp() }
        XCTAssertTrue(finish.isHittable, app.debugDescription)
        finish.tap()
        let entry = app.staticTexts["本课见过 3 个表达。尚无跟读或实战对话记录。"]
        XCTAssertTrue(entry.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertTrue(app.staticTexts["跟读 0 句 · 独立用过 0 个表达"].exists)
    }

    func testReplacingAndResumingAnUnfinishedLessonKeepsItsPractice() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-ui-test-workspaces", "-ui-test-learning-journal", "-ui-test-sample-lesson",
                               "-ui-test-unfinished-lesson", "-iosbox.pref.moduleEnglishCoachEnabled", "YES",
                               "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        app.launch()
        if UIDevice.current.userInterfaceIdiom == .pad { app.openWorkspaceDrawerIfNeeded() }
        app.openWorkspaceLibrary()
        app.selectWorkshopSection("学习")
        let original = app.staticTexts["Bookshop conversation"]
        XCTAssertTrue(original.waitForExistence(timeout: 5), app.debugDescription)
        app.buttons["排课微调"].tap()
        app.buttons["加载内置互动示例微课"].tap()
        XCTAssertTrue(app.staticTexts["Syncing Project Delays Gracefully"].waitForExistence(timeout: 5))
        let resume = app.buttons["继续未完成的微课"]
        XCTAssertTrue(resume.waitForExistence(timeout: 5))
        resume.tap()
        let choice = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Bookshop conversation")).firstMatch
        XCTAssertTrue(choice.waitForExistence(timeout: 5), app.debugDescription)
        choice.tap()
        XCTAssertTrue(original.waitForExistence(timeout: 5))
        XCTAssertFalse(resume.exists)
        let progress = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "实战对话 1 轮")).firstMatch
        for _ in 0..<12 where !progress.isHittable { app.swipeUp() }
        XCTAssertTrue(progress.isHittable, app.debugDescription)
        XCTAssertTrue(app.buttons["完成今日训练并记入学习日志"].exists)
    }

    func testEnableEnglishFromLibraryOpenStudyAndTurnItOffAgain() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-ui-test-workspaces", "-iosbox.pref.moduleEnglishCoachEnabled", "NO",
                               "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        app.launch()
        if UIDevice.current.userInterfaceIdiom == .pad { app.openWorkspaceDrawerIfNeeded() }
        app.openWorkspaceLibrary()
        let studyShortcut = app.buttons["workspace.workshop.study"]
        let isPhone = UIDevice.current.userInterfaceIdiom == .phone
        if isPhone { XCTAssertFalse(studyShortcut.exists) }

        app.setOptionalModule("optionalModules.english", enabled: true)
        app.selectWorkshopSection("学习")
        let onboardingHeadline = app.staticTexts["定制你的无课本 AI 语习私教"]
        XCTAssertTrue(onboardingHeadline.waitForExistence(timeout: 5), app.debugDescription)
        if isPhone {
            XCTAssertTrue(app.staticTexts["语习私教"].exists)
            app.navigationBars.buttons["完成"].firstMatch.tap()
        } else {
            app.selectWorkshopSection("书架")
        }
        app.setOptionalModule("optionalModules.english", enabled: false)
        XCTAssertFalse(studyShortcut.exists)
        XCTAssertFalse(onboardingHeadline.exists)
        if !isPhone {
            let categories = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "分类")).firstMatch
            if categories.isHittable { categories.tap() }
            XCTAssertFalse(app.buttons["学习"].exists)
        }
    }
}
