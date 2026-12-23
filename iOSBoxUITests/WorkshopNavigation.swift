import XCTest

@MainActor
extension XCUIApplication {
    func openWorkspaceDrawerIfNeeded(file: StaticString = #filePath, line: UInt = #line) {
        if navigationBars["历史"].isHittable || navigationBars["夜奔"].isHittable { return }
        if UIDevice.current.userInterfaceIdiom == .phone {
            let inbox = buttons["inbox.search"]
            let chatsTab = buttons["workspace.tab.conversation"]
            if !inbox.isHittable {
                if chatsTab.isHittable { chatsTab.tap() }
                else { navigationBars.buttons.element(boundBy: 0).tap() }
            }
            if !navigationBars["历史"].isHittable {
                let archive = buttons["inbox.archive"]
                (archive.isHittable ? archive : inbox).tap()
            }
            XCTAssertTrue(navigationBars["历史"].waitForExistence(timeout: 5), debugDescription, file: file, line: line)
            return
        }
        let history = buttons["chat.history"]
        if history.isHittable {
            history.tap()
        } else {
            let sidebarToggle = buttons.matching(NSPredicate(format: "label IN %@", ["显示边栏", "边栏", "Toggle Sidebar", "Sidebar", "夜奔"])).firstMatch
            if sidebarToggle.isHittable {
                sidebarToggle.tap()
            }
        }
        let list = navigationBars.matching(NSPredicate(format: "identifier IN %@", ["历史", "夜奔"])).firstMatch
        if !list.isHittable {
            XCTAssertTrue(list.wait(for: \.isHittable, toEqual: true, timeout: 5), debugDescription, file: file, line: line)
        }
    }

    func expandPadWorkspacesIfNeeded(file: StaticString = #filePath, line: UInt = #line) {
        openWorkspaceDrawerIfNeeded(file: file, line: line)
        let history = collectionViews["chat.history.list"]
        let chat = buttons["pad.space.chat"]
        for _ in 0..<4 {
            if chat.isHittable || !history.exists { break }
            history.swipeDown()
        }
        XCTAssertTrue(chat.wait(for: \.isHittable, toEqual: true, timeout: 5), debugDescription, file: file, line: line)
    }

    func openWorkspaceLibrary(file: StaticString = #filePath, line: UInt = #line) {
        if UIDevice.current.userInterfaceIdiom == .phone {
            let library = buttons["workspace.tab.library"]
            if !library.isHittable { openWorkspaceDrawerIfNeeded(file: file, line: line) }
            library.tap()
        } else {
            let workshop = buttons["资料库"]
            if !workshop.isHittable { expandPadWorkspacesIfNeeded(file: file, line: line) }
            workshop.tap()
        }
    }

    func openWorkspaceSettings(file: StaticString = #filePath, line: UInt = #line) {
        let workshopTab = buttons["workspace.tab.library"]
        let phoneSettings = buttons["workspace.settings"]
        if workshopTab.isHittable && !phoneSettings.isHittable { workshopTab.tap() }
        if phoneSettings.isHittable {
            phoneSettings.tap()
        } else {
            let settings = buttons["设置"].firstMatch
            if !settings.isHittable { openWorkspaceDrawerIfNeeded(file: file, line: line) }
            XCTAssertTrue(settings.isHittable, debugDescription, file: file, line: line)
            guard settings.isHittable else { return }
            settings.tap()
            if buttons["服务商与设置"].isHittable { buttons["服务商与设置"].tap() }
        }
        XCTAssertTrue(navigationBars["服务商与设置"].waitForExistence(timeout: 5), debugDescription, file: file, line: line)
    }

    func selectWorkshopSection(_ title: String, file: StaticString = #filePath, line: UInt = #line) {
        if title == "书架" {
            if UIDevice.current.userInterfaceIdiom == .pad {
                let shelf = buttons["pad.space.bookshelf"]
                if !shelf.isHittable { expandPadWorkspacesIfNeeded(file: file, line: line) }
                shelf.tap()
            } else {
                openWorkspaceLibrary(file: file, line: line)
                buttons["workspace.workshop.books"].tap()
            }
            return
        }
        openWorkspaceFriends(file: file, line: line)
        if title == "学习" {
            let coach = buttons["friends.coach"]
            // On iPad the transition to Friends can collapse the sidebar.
            // The row appears in the hierarchy before it has finished moving.
            if UIDevice.current.userInterfaceIdiom == .pad {
                let ready = XCTWaiter.wait(for: [settledPosition(of: coach)], timeout: 5)
                XCTAssertEqual(ready, .completed, debugDescription, file: file, line: line)
                guard ready == .completed else { return }
            }
            coach.tap()
        }
        if title == "圆桌" { buttons["friends.roundtables"].tap() }
    }

    func settledPosition(of button: XCUIElement) -> XCTNSPredicateExpectation {
        var previous: CGRect?
        let ready = NSPredicate { [self] _, _ in
            guard button.exists && button.isHittable && button.isEnabled else {
                previous = nil
                return false
            }
            let rect = button.frame
            defer { previous = rect }
            return !rect.isEmpty && rect == previous && frame.contains(rect)
        }
        return XCTNSPredicateExpectation(predicate: ready, object: nil)
    }

    func openWorkspaceFriends(file: StaticString = #filePath, line: UInt = #line) {
        if navigationBars["好友"].isHittable { return }
        if navigationBars["书架"].buttons["完成"].isHittable { navigationBars["书架"].buttons["完成"].tap() }
        let phone = UIDevice.current.userInterfaceIdiom == .phone
        let entry = buttons[phone ? "workspace.tab.friends" : "pad.space.friends"]
        if !entry.isHittable {
            if phone { openWorkspaceDrawerIfNeeded(file: file, line: line) }
            else { expandPadWorkspacesIfNeeded(file: file, line: line) }
        }
        XCTAssertTrue(entry.wait(for: \.isHittable, toEqual: true, timeout: 5), debugDescription, file: file, line: line)
        entry.tap()
    }

    func setOptionalModule(_ identifier: String, enabled: Bool, file: StaticString = #filePath, line: UInt = #line) {
        openWorkspaceFriends(file: file, line: line)
        let controls = buttons["friends.optionalModules"]
        for _ in 0..<5 where !controls.isHittable { swipeUp() }
        XCTAssertTrue(controls.isHittable, debugDescription, file: file, line: line)
        controls.tap()
        let row = switches[identifier]
        XCTAssertTrue(row.waitForExistence(timeout: 5), debugDescription, file: file, line: line)
        let nested = row.switches.firstMatch
        let control = nested.exists ? nested : row
        let initial = enabled ? "0" : "1"
        let target = enabled ? "1" : "0"
        XCTAssertTrue(control.wait(for: \.isHittable, toEqual: true, timeout: 5), debugDescription, file: file, line: line)
        XCTAssertEqual(control.value as? String, initial, file: file, line: line)
        control.tap()
        // The nested switch can be replaced when the journal link appears or disappears.
        // Observe the labelled row and only retry a missed tap if both values are unchanged.
        let changed = switches.matching(NSPredicate(format: "identifier == %@ AND value == %@", identifier, target)).firstMatch
        if !changed.waitForExistence(timeout: 4), row.exists, row.value as? String == initial,
           control.isHittable, control.value as? String == initial {
            control.tap()
        }
        XCTAssertTrue(changed.waitForExistence(timeout: 5), debugDescription, file: file, line: line)
        XCTAssertEqual(control.value as? String, target, file: file, line: line)
        let done = buttons["optionalModules.done"]
        done.tap()
        XCTAssertTrue(done.waitForNonExistence(timeout: 5), debugDescription, file: file, line: line)
    }
}

@MainActor
extension XCTestCase {
    func terminatePadAppBeforeRestoringOrientation(_ app: XCUIApplication) {
        guard UIDevice.current.userInterfaceIdiom == .pad else { return }
        // Register after the orientation reset. XCTest runs teardown blocks in reverse order.
        // Otherwise rotating the device can wait on the previous app's keyboard animations,
        // even before the next test has launched its own app.
        addTeardownBlock { @MainActor in
            app.terminate()
            XCTAssertTrue(app.wait(for: .notRunning, timeout: 5))
        }
    }

    func waitForSettledKeyboard(in app: XCUIApplication, nextTo element: XCUIElement) {
        let keyboard = app.keyboards.firstMatch
        if UIDevice.current.userInterfaceIdiom == .pad && !keyboard.waitForExistence(timeout: 2) {
            // A previous sheet may have left only the hardware-keyboard accessory bar.
            let accessory = app.buttons["键盘"].firstMatch
            if accessory.isHittable {
                accessory.tap()
                let show = app.buttons.matching(NSPredicate(
                    format: "label IN %@", ["显示键盘", "显示屏幕键盘", "Show Keyboard", "Show Onscreen Keyboard"]
                )).firstMatch
                if show.waitForExistence(timeout: 2) { show.tap() }
            }
        }
        XCTAssertTrue(keyboard.waitForExistence(timeout: 5), app.debugDescription)
        var previous: [CGRect]?
        let settled = NSPredicate { _, _ in
            guard keyboard.exists, element.isHittable else { return false }
            let frames = [keyboard.frame, element.frame]
            defer { previous = frames }
            return previous == frames
        }
        wait(for: [XCTNSPredicateExpectation(predicate: settled, object: nil)], timeout: 8)
    }
}
