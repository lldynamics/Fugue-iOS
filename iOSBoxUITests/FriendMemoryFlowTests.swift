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
            // Native TabView can publish the localized buttons before their SwiftUI identifiers.
            // Scope the name to the system tab bar so a content button cannot satisfy this step.
            let nativeBar = app.tabBars.firstMatch
            let friendsTab: XCUIElement
            if nativeBar.exists {
                friendsTab = nativeBar.buttons.matching(NSPredicate(format: "label == %@", "好友")).element
            } else {
                friendsTab = app.buttons["workspace.tab.friends"]
            }
            XCTAssertTrue(friendsTab.waitForExistence(timeout: 5), app.debugDescription)
            XCTAssertTrue(friendsTab.wait(for: \.isHittable, toEqual: true, timeout: 5), app.debugDescription)
            XCTAssertEqual(friendsTab.label, "好友")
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
        let raw = app.textViews["待导入文字"]
        XCTAssertTrue(raw.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertTrue(app.buttons["文字"].isSelected)
        XCTAssertTrue(app.buttons["聊天记录"].exists)
        XCTAssertTrue(app.buttons["从文件选择"].exists)
        XCTAssertFalse(app.buttons["博客文章"].exists)
        XCTAssertFalse(app.buttons["添加订阅"].exists)
        XCTAssertFalse(app.textFields["博客主页或 RSS / Atom 地址"].exists)
        let preview = app.buttons["预览提取结果"]
        XCTAssertFalse(preview.isEnabled)
        let article = "Field notes from the river trail"
        raw.tap()
        raw.typeText(article)
        XCTAssertTrue(preview.wait(for: \.isEnabled, toEqual: true, timeout: 5))
        // On iPad the sheet and its toolbar move together as the keyboard opens.
        if UIDevice.current.userInterfaceIdiom == .pad {
            waitForSettledKeyboard(in: app, nextTo: preview)
        }
        XCTAssertEqual(raw.value as? String, article)
        preview.tap()
        let excerpt = app.textViews["参考片段"]
        XCTAssertTrue(excerpt.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertEqual(excerpt.value as? String, article)
        app.navigationBars["核对参考资料"].buttons["保存"].tap()
        let saved = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", article)).firstMatch
        XCTAssertTrue(saved.waitForExistence(timeout: 5), app.debugDescription)
    }

    func testArchivedRoundtableIsNotInFriendsDirectory() {
        let app = launchFriendsWorkspace(useFriendsTab: true)
        let add = app.navigationBars.buttons["friends.addMenu"]
        XCTAssertTrue(add.waitForExistence(timeout: 8), app.debugDescription)
        // iPad keeps the chat history in a sibling column when the Friends workspace opens.
        let directory = app.collectionViews["friends.chatList"]
        XCTAssertTrue(directory.staticTexts["人物档案"].waitForExistence(timeout: 5), app.debugDescription)
        let archived = NSPredicate(format: "label BEGINSWITH %@", "读书小组")
        XCTAssertEqual(directory.descendants(matching: .any).matching(archived).count, 0, app.debugDescription)
        let history = app.collectionViews["chat.history.list"]
        let archivedInHistory = history.exists ? history.buttons.matching(archived).count : 0
        XCTAssertEqual(app.collectionViews.buttons.matching(archived).count, archivedInHistory, app.debugDescription)
        XCTAssertFalse(app.collectionViews.staticTexts["圆桌群聊"].exists)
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
        for (action, title) in [("新建人物档案", "人物档案"), ("从书中创建好友", "书中好友")] {
            XCTAssertFalse(app.buttons[action].exists)
            menu.tap()
            XCTAssertFalse(app.buttons["发起圆桌群聊"].exists)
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
        if UIDevice.current.userInterfaceIdiom == .pad && !openMemoryButton.exists {
            // A narrow iPad workspace opens on the directory without a detail pane.
            let persona = app.collectionViews["friends.chatList"].buttons["林舟"]
            XCTAssertTrue(persona.waitForExistence(timeout: 5), app.debugDescription)
            persona.tap()
        }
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
        app.typePinyinFixture(["每周日清晨在", "东山步道观鸟"], into: entryInput)

        let confirmAdd = app.buttons["friendMemory.confirmAddEntry"]
        waitForSettledKeyboard(in: app, nextTo: confirmAdd)
        XCTAssertTrue(confirmAdd.isEnabled)
        app.tapAfterTyping(confirmAdd)
        XCTAssertTrue(entryInput.waitForNonExistence(timeout: 6), app.debugDescription)

        XCTAssertTrue(app.staticTexts["每周日清晨在东山步道观鸟"].waitForExistence(timeout: 5), app.debugDescription)

        let editSummaryButton = app.buttons["friendMemory.editSummary"]
        XCTAssertTrue(editSummaryButton.waitForExistence(timeout: 5), app.debugDescription)
        app.tapAfterTyping(editSummaryButton)

        let summaryField = app.descendants(matching: .any).matching(identifier: "friendMemory.summaryInput").firstMatch
        XCTAssertTrue(summaryField.waitForExistence(timeout: 5), app.debugDescription)
        let clearSummary = app.buttons["清空小结"]
        XCTAssertTrue(clearSummary.exists)
        XCTAssertFalse(clearSummary.isEnabled)
        app.tapAfterTyping(summaryField)
        app.typePinyinFixture(["常交流田野", "观察手记"], into: summaryField)
        XCTAssertTrue(clearSummary.wait(for: \.isEnabled, toEqual: true, timeout: 5))
        let save = app.navigationBars["编辑关系小结"].buttons["保存"]
        waitForSettledKeyboard(in: app, nextTo: save)
        app.tapAfterTyping(save)
        XCTAssertTrue(summaryField.waitForNonExistence(timeout: 6), app.debugDescription)

        XCTAssertTrue(app.staticTexts["常交流田野观察手记"].waitForExistence(timeout: 5), app.debugDescription)

        app.tapAfterTyping(sheetNav.buttons["完成"])

        let privateChatButton = app.buttons["与 林舟 私聊"]
        for _ in 0..<20 where sheetNav.exists || !privateChatButton.isHittable {
            RunLoop.current.run(until: Date().addingTimeInterval(0.15))
        }
        XCTAssertTrue(privateChatButton.isHittable, app.debugDescription)
        app.tapAfterTyping(privateChatButton)

        let chatMemoryToolbarButton = app.buttons["chat.friendMemory"]
        XCTAssertTrue(chatMemoryToolbarButton.waitForExistence(timeout: 6), app.debugDescription)
        app.tapAfterTyping(chatMemoryToolbarButton)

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
        app.tapAfterTyping(clearAll)

        let confirmClear = app.buttons["清空全部记忆"]
        XCTAssertTrue(confirmClear.waitForExistence(timeout: 5), app.debugDescription)
        app.tapAfterTyping(confirmClear)

        XCTAssertTrue(syncedEntry.waitForNonExistence(timeout: 5), app.debugDescription)
        XCTAssertTrue(clearAll.waitForNonExistence(timeout: 5), app.debugDescription)
        app.tapAfterTyping(app.navigationBars["好友持续记忆"].buttons["完成"])
        app.tapAfterTyping(chatMemoryToolbarButton)
        XCTAssertTrue(sheetNav.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertFalse(syncedEntry.exists, app.debugDescription)
        XCTAssertFalse(app.staticTexts["常交流田野观察手记"].exists, app.debugDescription)
        app.tapAfterTyping(app.navigationBars["好友持续记忆"].buttons["完成"])
    }

    func testBookFriendMemorySheetDisplaysChapterScopeAndToggles() {
        let app = launchFriendsWorkspace()

        let bookFriendMemoryButton = app.buttons["旅人 的好友记忆"]
        if UIDevice.current.userInterfaceIdiom == .pad && !bookFriendMemoryButton.exists {
            let bookFriendRow = app.collectionViews["friends.chatList"].buttons.containing(.staticText, identifier: "旅人").firstMatch
            XCTAssertTrue(bookFriendRow.waitForExistence(timeout: 5), app.debugDescription)
            bookFriendRow.tap()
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
