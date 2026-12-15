import XCTest

@MainActor
final class OptionalModuleFlowTests: XCTestCase {
    func testFriendsCoachLinksIntoLearningHubWithoutRoundtableWhenDirectoryDisabled() {
        continueAfterFailure = false
        let app = XCUIApplication()
        // Returning learners have already completed setup. Isolate their profile from prior launches.
        app.launchArguments = ["-ui-test-workspaces", "-ui-test-personas", "-ui-test-learning-journal",
                               "-ui-test-sample-lesson", "-iosbox.pref.moduleBookFriendsEnabled", "NO",
                               "-iosbox.pref.moduleEnglishCoachEnabled", "YES", "-iosbox.pref.moduleGroupChatEnabled", "YES",
                               "-iosbox.pref.simpleDailyMode", "NO", "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        app.launch()
        app.openWorkspaceLibrary()
        XCTAssertTrue(app.navigationBars["资料库"].waitForExistence(timeout: 5), app.debugDescription)
        for id in ["friends.coach", "friends.roundtables", "workspace.workshop.study", "workspace.workshop.roundtables", "workspace.workshop.presets"] {
            XCTAssertFalse(app.buttons[id].exists)
        }

        app.openWorkspaceFriends()
        XCTAssertFalse(app.buttons["friends.roundtables"].exists)
        let coach = app.buttons["friends.coach"]
        XCTAssertTrue(coach.waitForExistence(timeout: 5), app.debugDescription)
        coach.tap()
        let today = app.buttons.matching(NSPredicate(format: "label == %@ AND selected == YES", "今日英语")).firstMatch
        XCTAssertTrue(today.waitForExistence(timeout: 5), app.debugDescription)
        let back = app.navigationBars.buttons["BackButton"].firstMatch
        let learning = app.navigationBars.buttons["继续学习"].firstMatch
        let returnToHub = learning.exists ? learning : back
        XCTAssertTrue(returnToHub.waitForExistence(timeout: 5), app.debugDescription)
        returnToHub.tap()
        XCTAssertTrue(app.buttons["study.hub.goal"].waitForExistence(timeout: 5), app.debugDescription)
        let english = app.buttons["study.hub.english"]
        XCTAssertTrue(english.isHittable, app.debugDescription)
        english.tap()
        XCTAssertTrue(today.waitForExistence(timeout: 5), app.debugDescription)
    }

    private func openJournalWithModuleDisabled(_ arguments: [String] = []) -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-ui-test-workspaces", "-ui-test-learning-journal",
                               "-iosbox.pref.moduleEnglishCoachEnabled", "NO",
                               "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"] + arguments
        app.launch()
        if UIDevice.current.userInterfaceIdiom == .pad { app.openWorkspaceDrawerIfNeeded() }
        app.openWorkspaceFriends()
        let manage = app.buttons["friends.optionalModules"]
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
        openEnglishFromLearningHome(in: app)
        let finish = app.buttons["完成今日训练并记入学习日志"]
        for _ in 0..<12 where !finish.isHittable { app.swipeUp() }
        XCTAssertTrue(finish.isHittable, app.debugDescription)
        finish.tap()
        // Finishing the last lesson clears the home progress card, but must keep this sheet open.
        let journal = app.buttons.matching(NSPredicate(format: "label == %@ AND selected == YES", "学习日志")).firstMatch
        XCTAssertTrue(journal.waitForExistence(timeout: 5), app.debugDescription)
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
        openEnglishFromLearningHome(in: app)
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

    private func openEnglishFromLearningHome(in app: XCUIApplication) {
        let home = app.buttons["study.home"].firstMatch
        XCTAssertTrue(home.waitForExistence(timeout: 10), app.debugDescription)
        home.tap()
        let english = app.buttons["study.hub.english"]
        XCTAssertTrue(english.waitForExistence(timeout: 5), app.debugDescription)
        english.tap()
    }

    func testEnableEnglishFromFriendsOpenStudyAndTurnItOffAgain() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-ui-test-workspaces", "-ui-test-learning-journal", "-iosbox.pref.moduleEnglishCoachEnabled", "NO",
                               "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        app.launch()
        if UIDevice.current.userInterfaceIdiom == .pad { app.openWorkspaceDrawerIfNeeded() }
        app.openWorkspaceFriends()
        let studyShortcut = app.buttons["friends.coach"]
        XCTAssertFalse(studyShortcut.exists)

        app.setOptionalModule("optionalModules.english", enabled: true)
        XCTAssertTrue(studyShortcut.waitForExistence(timeout: 5), app.debugDescription)
        studyShortcut.tap()
        let today = app.buttons.matching(NSPredicate(format: "label == %@ AND selected == YES", "今日英语")).firstMatch
        // A fresh profile must finish setup before the lesson tabs become available.
        // Take the offline sample path, never the model-backed lesson generator.
        let startSample = app.buttons["保存偏好并开启首节体验课"]
        XCTAssertTrue(startSample.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertFalse(today.exists)
        for _ in 0..<4 where !startSample.isHittable { app.swipeUp() }
        XCTAssertTrue(startSample.isHittable, app.debugDescription)
        startSample.tap()
        XCTAssertTrue(today.waitForExistence(timeout: 5), app.debugDescription)
        app.navigationBars.buttons["完成"].firstMatch.tap()
        XCTAssertTrue(today.waitForNonExistence(timeout: 5), app.debugDescription)
        app.setOptionalModule("optionalModules.english", enabled: false)
        XCTAssertTrue(studyShortcut.waitForNonExistence(timeout: 5), app.debugDescription)
        XCTAssertFalse(today.exists)
    }
}
