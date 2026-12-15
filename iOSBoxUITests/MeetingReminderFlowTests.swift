import XCTest

@MainActor
final class MeetingReminderFlowTests: XCTestCase {
    func testSelectTaskChangeDateAndReturnToOriginalMeeting() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        let chat = "0BA84AA4-3E51-4461-AFDC-6659A6A62E32"
        let source = UUID().uuidString
        app.launchEnvironment["UI_TEST_MEETING_SOURCE"] = source
        let taskTitle = "小陈发报价 \(source.prefix(6))"
        app.launchEnvironment["UI_TEST_MEETING_TASK"] = taskTitle
        let reply = "9EA513E6-C94A-43D7-8F70-0CA2DF9BF67D"
        app.launchArguments = ["-ui-test-workspaces", "-ui-test-meeting-reminders", "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        app.launch()
        app.open(try XCTUnwrap(URL(string: "iosbox://meeting/\(chat)/\(reply)")))
        let open = app.buttons["reply.meetingReminders"].firstMatch
        XCTAssertTrue(open.wait(for: \.isHittable, toEqual: true, timeout: 12), app.debugDescription)
        open.tap()
        let save = app.buttons["meetingReminders.save"]
        XCTAssertTrue(save.waitForExistence(timeout: 5))
        XCTAssertFalse(save.isEnabled)
        app.buttons[taskTitle].tap()
        XCTAssertTrue(save.isEnabled)
        let toggle = app.switches["设置截止日期"]
        let control = toggle.switches.firstMatch.exists ? toggle.switches.firstMatch : toggle
        XCTAssertEqual(control.value as? String, "1")
        control.tap()
        XCTAssertEqual(control.value as? String, "0")
        control.tap()
        XCTAssertTrue(app.descendants(matching: .any)["meetingReminders.due"].firstMatch.waitForExistence(timeout: 5), app.debugDescription)
        if ProcessInfo.processInfo.environment["SIMULATOR_DEVICE_NAME"]?.hasPrefix("NightRun-Meeting-Test-") == true {
            save.tap()
            XCTAssertTrue(app.staticTexts["已存入提醒事项"].waitForExistence(timeout: 8), app.debugDescription)
            XCTAssertFalse(save.isEnabled)
            app.buttons["关闭"].tap()
            try openSourceInSystemReminders(taskTitle, app: app)
        } else {
            app.buttons["关闭"].tap()
            XCUIDevice.shared.press(.home)
            app.open(try XCTUnwrap(URL(string: "iosbox://meeting/\(chat)/\(source)")))
        }
        let original = app.staticTexts["会议原话：小陈下周给客户发报价。"].firstMatch
        XCTAssertTrue(original.wait(for: \.isHittable, toEqual: true, timeout: 10))
        if UIDevice.current.userInterfaceIdiom == .phone {
            let bar = app.navigationBars["会议待办测试"]
            XCTAssertTrue(bar.exists)
            XCTAssertGreaterThanOrEqual(original.frame.minY, bar.frame.maxY - 0.5)
        }
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = "Meeting source"
        shot.lifetime = .keepAlways
        add(shot)
    }
    private func openSourceInSystemReminders(_ title: String, app: XCUIApplication) throws {
        let reminders = XCUIApplication(bundleIdentifier: "com.apple.reminders")
        reminders.launch()
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        // A new simulator can show welcome, iCloud, and notification screens in sequence.
        let deny = springboard.alerts.buttons.matching(NSPredicate(format: "label IN %@", ["不允许", "Don’t Allow", "Don't Allow"])).firstMatch
        let onboarding = reminders.buttons.matching(NSPredicate(format: "label IN %@", ["继续", "Continue", "以后", "Later", "Not Now"])).firstMatch
        for _ in 0..<6 {
            if deny.exists && deny.isHittable { deny.tap() }
            else if onboarding.waitForExistence(timeout: 1) { onboarding.tap() }
            else { break }
        }
        let row = reminders.cells.matching(NSPredicate(format: "label BEGINSWITH %@", title)).firstMatch
        if !row.waitForExistence(timeout: 2) {
            let all = reminders.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH %@ OR label BEGINSWITH %@", "全部", "All")).firstMatch
            if all.exists { all.tap() }
        }
        let link = row.links.matching(NSPredicate(format: "label BEGINSWITH[c] %@", "iosbox://meeting/")).firstMatch
        // Repeated runs append independent reminders below the first screen of this simulator.
        let list = reminders.collectionViews["RemindersList.ID.RemindersTable"]
        for _ in 0..<6 {
            if link.exists && link.isHittable { break }
            guard list.exists else { break }
            list.swipeUp()
        }
        XCTAssertTrue(row.waitForExistence(timeout: 5), reminders.debugDescription)
        guard row.exists else { return }
        XCTAssertTrue(link.waitForExistence(timeout: 4), reminders.debugDescription)
        guard link.exists else { return }
        XCTAssertTrue(link.isHittable)
        link.tap()
        let confirm = springboard.buttons.matching(NSPredicate(format: "label IN %@", ["打开", "Open"])).firstMatch
        if confirm.waitForExistence(timeout: 2) { confirm.tap() }
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 6))
    }
}
