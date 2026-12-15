import XCTest

@MainActor final class ScheduledGroupFlowTests: XCTestCase {
    func testCreateAuthorizePauseAndDeleteGroupInSettings() throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .phone)
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-ui-test-workspaces", "-ui-test-personas", "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        app.launch()
        app.openWorkspaceSettings()
        let localProvider = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "本地模型")).firstMatch
        // After unit tests the simulator can launch the normal app process without our fixture
        // arguments. Confirm the seeded account before testing any task-group interaction.
        if !localProvider.waitForExistence(timeout: 3) {
            app.terminate()
            XCTAssertTrue(app.wait(for: .notRunning, timeout: 5))
            app.launch()
            app.openWorkspaceSettings()
        }
        XCTAssertTrue(localProvider.waitForExistence(timeout: 5), app.debugDescription)
        let search = app.searchFields["搜索设置或服务商"]
        search.tap()
        search.typeText("scheduled")
        let entry = app.buttons["settings.scheduledTaskGroups"]
        XCTAssertTrue(entry.waitForExistence(timeout: 5))
        entry.tap()
        app.buttons["创建任务组"].tap()
        let name = "UI-" + UUID().uuidString.prefix(8)
        app.textFields["任务组名称"].tap()
        app.textFields["任务组名称"].typeText(name)
        app.textFields["任务名称"].tap()
        app.textFields["任务名称"].typeText("Daily")
        let input = app.descendants(matching: .any).matching(identifier: "scheduled.prompt.input").firstMatch
        input.tap()
        input.typeText("hello")
        app.buttons["scheduled.prompt.model"].tap()
        let model = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "sample-a")).firstMatch
        XCTAssertTrue(model.waitForExistence(timeout: 5), app.debugDescription)
        model.tap()
        let save = app.buttons["授权并保存"]
        XCTAssertTrue(save.isEnabled, app.debugDescription)
        save.tap()
        let allow = app.buttons["确认授权任务组"]
        XCTAssertTrue(allow.waitForExistence(timeout: 5), app.debugDescription)
        allow.tap()
        // The row also announces its latest run. Locate it by the exact title inside it.
        let group = app.buttons.containing(.staticText, identifier: name).firstMatch
        XCTAssertTrue(group.waitForExistence(timeout: 5), app.debugDescription)
        group.tap()
        app.buttons["暂停自动运行"].tap()
        XCTAssertTrue(app.staticTexts["已暂停"].waitForExistence(timeout: 5))
        app.buttons["删除任务组及记录"].tap()
        app.buttons["删除"].tap()
        XCTAssertTrue(app.buttons["创建任务组"].waitForExistence(timeout: 5))
        XCTAssertFalse(group.exists)
    }
}
