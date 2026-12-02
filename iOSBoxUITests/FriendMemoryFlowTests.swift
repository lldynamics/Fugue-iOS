import XCTest

@MainActor
final class FriendMemoryFlowTests: XCTestCase {
    private func launchFriendsWorkspace(
        useFriendsTab: Bool = false,
        fixtures: [String] = ["-ui-test-source-layout", "-ui-test-personas"]
    ) -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = [
            "-ui-test-workspaces",
            "-iosbox.pref.moduleGroupChatEnabled", "YES",
            "-AppleLanguages", "(zh-Hans)",
            "-AppleLocale", "zh_CN"
        ] + fixtures
        app.launch()
        if UIDevice.current.userInterfaceIdiom == .phone {
            XCTAssertTrue(app.buttons["inbox.resume"].waitForExistence(timeout: 8), app.debugDescription)
            let friendsTab = app.buttons["workspace.tab.friends"]
            XCTAssertTrue(friendsTab.waitForExistence(timeout: 5), app.debugDescription)
            friendsTab.tap()
            if !app.navigationBars["好友"].waitForExistence(timeout: 3) {
                friendsTab.tap()
            }
            XCTAssertTrue(app.navigationBars["好友"].waitForExistence(timeout: 5), app.debugDescription)
        } else if useFriendsTab {
            let friends = app.buttons["pad.space.friends"]
            if !friends.isHittable { app.expandPadWorkspacesIfNeeded() }
            friends.tap()
        } else {
            app.openWorkspaceLibrary()
            app.selectWorkshopSection("好友")
        }
        return app
    }

    func testFriendCreationIsOnlyInTheToolbarMenu() {
        let app = launchFriendsWorkspace(useFriendsTab: true)
        verifyFriendCreationMenu(in: app)

        app.openWorkspaceLibrary()
        app.selectWorkshopSection("好友")
        verifyFriendCreationMenu(in: app)
    }

    func testProfileReferenceEditorOffersManualArticleImportWithoutGroupSubscriptions() {
        let app = launchFriendsWorkspace(useFriendsTab: true)
        app.navigationBars.buttons["friends.addMenu"].tap()
        app.buttons["新建人物档案"].tap()
        let sources = app.buttons["人物参考资料"]
        for _ in 0..<4 where !sources.isHittable { app.swipeUp() }
        XCTAssertTrue(sources.isHittable, app.debugDescription)
        sources.tap()
        let add = app.buttons["导入参考资料"]
        XCTAssertTrue(add.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertFalse(app.buttons["添加订阅"].exists)
        XCTAssertFalse(app.textFields["博客主页或 RSS / Atom 地址"].exists)
        add.tap()
        app.buttons["博客文章"].tap()
        XCTAssertTrue(app.buttons["查看可导入的文章"].waitForExistence(timeout: 5))
    }

    func testExistingGroupOpensFromFriendsDirectory() {
        let app = launchFriendsWorkspace(useFriendsTab: true)
        let group = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "读书小组")).firstMatch
        XCTAssertTrue(group.waitForExistence(timeout: 5), app.debugDescription)
        group.tap()
        let enter = app.buttons["进入群聊"]
        if enter.exists { enter.tap() }
        let title = app.navigationBars.buttons.matching(NSPredicate(format: "label CONTAINS %@", "读书小组")).firstMatch
        XCTAssertTrue(title.waitForExistence(timeout: 5), app.debugDescription)
    }

    func testEmptyFriendSectionsStayHiddenUntilTheyHaveContent() {
        let app = launchFriendsWorkspace(useFriendsTab: true, fixtures: ["-ui-test-personas"])
        let headings = app.collectionViews.staticTexts
        XCTAssertTrue(headings["人物档案"].waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertFalse(headings["书中好友"].exists)
        XCTAssertFalse(headings["圆桌群聊"].exists)

        let search = app.searchFields["搜索好友或书名"]
        if !search.isHittable { app.buttons["林舟"].swipeDown() }
        search.tap()
        search.typeText("missingxyz")
        XCTAssertTrue(headings["人物档案"].waitForNonExistence(timeout: 5))
        XCTAssertFalse(app.staticTexts["暂无好友"].exists)
        XCTAssertFalse(headings["书中好友"].exists)
        XCTAssertFalse(headings["圆桌群聊"].exists)
        search.buttons.firstMatch.tap()
        XCTAssertTrue(headings["人物档案"].waitForExistence(timeout: 5))
    }

    func testEmptyFriendsDirectoryKeepsAddMenu() {
        let app = launchFriendsWorkspace(useFriendsTab: true, fixtures: [])
        verifyEmptyFriendsDirectory(in: app)
        app.openWorkspaceLibrary()
        app.selectWorkshopSection("好友")
        verifyEmptyFriendsDirectory(in: app)
    }

    private func verifyEmptyFriendsDirectory(in app: XCUIApplication) {
        XCTAssertTrue(app.staticTexts["暂无好友"].waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertTrue(app.staticTexts["点右上角「＋」添加好友。"].exists)
        for title in ["人物档案", "书中好友", "圆桌群聊"] {
            XCTAssertFalse(app.collectionViews.staticTexts[title].exists)
        }
        let menu = app.navigationBars.buttons["friends.addMenu"]
        XCTAssertEqual(app.buttons.matching(NSPredicate(format: "label == %@", "添加好友")).count, 1)
        XCTAssertTrue(menu.isHittable)
        menu.tap()
        app.buttons["从书中创建好友"].tap()
        app.navigationBars["书中好友"].buttons["取消"].tap()
    }

    private func verifyFriendCreationMenu(in app: XCUIApplication) {
        let menu = app.navigationBars.buttons["friends.addMenu"]
        XCTAssertTrue(menu.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertEqual(app.buttons.matching(identifier: "friends.addMenu").count, 1)
        XCTAssertGreaterThan(menu.frame.midX, app.frame.midX)
        for (action, title) in [("新建人物档案", "人物档案"), ("从书中创建好友", "书中好友"), ("发起圆桌群聊", "发起圆桌群聊")] {
            XCTAssertFalse(app.buttons[action].exists)
            menu.tap()
            let option = app.buttons[action]
            XCTAssertTrue(option.waitForExistence(timeout: 5), app.debugDescription)
            option.tap()
            let cancel = app.navigationBars[title].buttons["取消"]
            XCTAssertTrue(cancel.waitForExistence(timeout: 5), app.debugDescription)
            cancel.tap()
        }
    }

    func testPersonaMemoryFlowsBetweenFriendsListAndPrivateChat() {
        let app = launchFriendsWorkspace()

        let openMemoryButton = app.buttons["林舟 的好友记忆"]
        XCTAssertTrue(openMemoryButton.waitForExistence(timeout: 6), app.debugDescription)
        openMemoryButton.tap()

        let sheetNav = app.navigationBars["好友持续记忆"]
        XCTAssertTrue(sheetNav.waitForExistence(timeout: 6), app.debugDescription)

        let addEntryButton = app.buttons["friendMemory.addEntry"]
        XCTAssertTrue(addEntryButton.waitForExistence(timeout: 5), app.debugDescription)
        addEntryButton.tap()

        let entryInput = app.descendants(matching: .any).matching(identifier: "friendMemory.newEntryInput").firstMatch
        XCTAssertTrue(entryInput.waitForExistence(timeout: 5), app.debugDescription)
        entryInput.tap()
        entryInput.typeText("每周日清晨在东山步道观鸟")

        let confirmAdd = app.buttons["friendMemory.confirmAddEntry"]
        XCTAssertTrue(confirmAdd.isEnabled)
        confirmAdd.tap()

        XCTAssertTrue(app.staticTexts["每周日清晨在东山步道观鸟"].waitForExistence(timeout: 5), app.debugDescription)

        let editSummaryButton = app.buttons["friendMemory.editSummary"]
        XCTAssertTrue(editSummaryButton.waitForExistence(timeout: 5), app.debugDescription)
        editSummaryButton.tap()

        let summaryField = app.descendants(matching: .any).matching(identifier: "friendMemory.summaryInput").firstMatch
        XCTAssertTrue(summaryField.waitForExistence(timeout: 5), app.debugDescription)
        summaryField.tap()
        summaryField.typeText("常交流田野观察手记")
        app.navigationBars["编辑关系小结"].buttons["保存"].tap()

        XCTAssertTrue(app.staticTexts["常交流田野观察手记"].waitForExistence(timeout: 5), app.debugDescription)

        sheetNav.buttons["完成"].tap()

        let privateChatButton = app.buttons["与 林舟 私聊"]
        for _ in 0..<20 where sheetNav.exists || !privateChatButton.isHittable {
            RunLoop.current.run(until: Date().addingTimeInterval(0.15))
        }
        XCTAssertTrue(privateChatButton.isHittable, app.debugDescription)
        privateChatButton.tap()

        let chatMemoryToolbarButton = app.buttons["chat.friendMemory"]
        XCTAssertTrue(chatMemoryToolbarButton.waitForExistence(timeout: 6), app.debugDescription)
        chatMemoryToolbarButton.tap()

        XCTAssertTrue(app.navigationBars["好友持续记忆"].waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertTrue(app.staticTexts["常交流田野观察手记"].waitForExistence(timeout: 5), app.debugDescription)
        let syncedEntry = app.staticTexts["每周日清晨在东山步道观鸟"]
        for _ in 0..<3 where !syncedEntry.exists {
            app.swipeUp()
        }
        XCTAssertTrue(syncedEntry.exists, app.debugDescription)

        let clearAll = app.buttons["friendMemory.clearAll"]
        for _ in 0..<3 where !clearAll.isHittable {
            app.swipeUp()
        }
        XCTAssertTrue(clearAll.waitForExistence(timeout: 5), app.debugDescription)
        clearAll.tap()

        let confirmClear = app.buttons["清空全部记忆"]
        XCTAssertTrue(confirmClear.waitForExistence(timeout: 5), app.debugDescription)
        confirmClear.tap()

        XCTAssertTrue(syncedEntry.waitForNonExistence(timeout: 5), app.debugDescription)
        XCTAssertTrue(clearAll.waitForNonExistence(timeout: 5), app.debugDescription)
        app.navigationBars["好友持续记忆"].buttons["完成"].tap()
        chatMemoryToolbarButton.tap()
        XCTAssertTrue(sheetNav.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertFalse(syncedEntry.exists, app.debugDescription)
        XCTAssertFalse(app.staticTexts["常交流田野观察手记"].exists, app.debugDescription)
        app.navigationBars["好友持续记忆"].buttons["完成"].tap()
    }

    func testBookFriendMemorySheetDisplaysChapterScopeAndToggles() {
        let app = launchFriendsWorkspace()

        let bookFriendMemoryButton = app.buttons["旅人 的好友记忆"]
        if UIDevice.current.userInterfaceIdiom == .pad && !bookFriendMemoryButton.exists {
            let bookFriendRow = app.buttons.containing(.staticText, identifier: "旅人").firstMatch
            if bookFriendRow.waitForExistence(timeout: 5) {
                bookFriendRow.tap()
            }
        }
        for _ in 0..<3 where !bookFriendMemoryButton.isHittable {
            app.swipeUp()
        }
        XCTAssertTrue(bookFriendMemoryButton.waitForExistence(timeout: 6), app.debugDescription)
        bookFriendMemoryButton.tap()

        let sheetNav = app.navigationBars["好友持续记忆"]
        XCTAssertTrue(sheetNav.waitForExistence(timeout: 6), app.debugDescription)
        XCTAssertTrue(
            app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@ AND label CONTAINS %@", "山路手记", "启程")).firstMatch.exists,
            app.debugDescription
        )

        let enableToggle = app.switches["friendMemory.enableToggle"]
        let autoExtractToggle = app.switches["friendMemory.autoExtractToggle"]
        XCTAssertTrue(enableToggle.exists)
        XCTAssertTrue(autoExtractToggle.exists)

        sheetNav.buttons["完成"].tap()
    }
}
