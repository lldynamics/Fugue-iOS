import XCTest

@MainActor
final class PhoneInboxFlowTests: XCTestCase {
    private func wideTab(_ label: String, id: String, in app: XCUIApplication) -> XCUIElement {
        // On a native tab bar, the label remains available even when SwiftUI omits the ID.
        let bar = app.tabBars.firstMatch
        if bar.exists {
            return bar.buttons.matching(NSPredicate(format: "label == %@", label)).element
        }
        return app.buttons[id]
    }

    private func launch(_ arguments: [String] = []) throws -> XCUIApplication {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .phone)
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-ui-test-workspaces", "-ui-test-source-layout", "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"] + arguments
        app.launch()
        let window = app.windows.firstMatch
        let isWide = window.horizontalSizeClass == .regular && window.verticalSizeClass == .regular && window.frame.width >= 640
        let entry = isWide ? wideTab("好友", id: "workspace.tab.friends", in: app) : app.buttons["inbox.resume"]
        XCTAssertTrue(entry.waitForExistence(timeout: 8), app.debugDescription)
        if isWide { XCTAssertEqual(entry.label, "好友") }
        return app
    }

    private func goBack(in app: XCUIApplication) {
        let systemBack = app.buttons["BackButton"].firstMatch
        (systemBack.isHittable ? systemBack : app.navigationBars.buttons.element(boundBy: 0)).tap()
    }

    func testLegacyComparisonDisplaysBothAnswersInConversation() throws {
        let originalOrientation = XCUIDevice.shared.orientation
        XCUIDevice.shared.orientation = .portrait
        defer { XCUIDevice.shared.orientation = originalOrientation }
        let app = try launch()
        try XCTSkipUnless(app.windows.firstMatch.horizontalSizeClass == .compact,
                          "Requires an iPhone with compact width in portrait.")
        app.buttons["inbox.archive"].tap()
        let chat = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "访谈笔记对比")).firstMatch
        XCTAssertTrue(chat.waitForExistence(timeout: 5))
        chat.tap()

        let firstAnswer = app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH %@ OR (identifier == %@ AND value BEGINSWITH %@)", "按问题整理。", "reply.paragraph", "按问题整理。")).firstMatch
        let secondAnswer = app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH %@ OR (identifier == %@ AND value BEGINSWITH %@)", "按主题整理。", "reply.paragraph", "按主题整理。")).firstMatch
        XCTAssertTrue(firstAnswer.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertTrue(secondAnswer.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertFalse(app.buttons["并排横滑"].exists)
    }

    func testComposerSuggestionFillsDraftWithoutSendingWithKeyboardVisible() throws {
        let app = try launch()
        try XCTSkipUnless(app.windows.firstMatch.horizontalSizeClass == .compact)
        app.buttons["inbox.archive"].tap()
        let chat = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "访谈笔记对比")).firstMatch
        XCTAssertTrue(chat.waitForExistence(timeout: 5))
        chat.tap()
        let input = app.descendants(matching: .any).matching(identifier: "chatComposer.input").firstMatch
        XCTAssertTrue(input.waitForExistence(timeout: 5))
        input.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
        let picker = app.buttons["composer.suggestReply"]
        XCTAssertTrue(picker.isHittable, app.debugDescription)
        picker.tap()
        let first = app.buttons["composer.replySuggestion.0"]
        let second = app.buttons["composer.replySuggestion.1"]
        XCTAssertTrue(first.waitForExistence(timeout: 12), app.debugDescription)
        XCTAssertTrue(first.isHittable)
        XCTAssertTrue(second.isHittable)
        XCTAssertLessThanOrEqual(first.frame.maxY, second.frame.minY)
        let proposed = first.label
        first.tap()
        XCTAssertFalse(first.exists)
        XCTAssertEqual(input.value as? String, proposed)
        let message = app.staticTexts.matching(NSPredicate(format: "label == %@", proposed)).firstMatch
        XCTAssertFalse(message.exists, "The proposed reply must remain a draft")
        input.typeText("7")
        XCTAssertTrue((input.value as? String)?.contains("7") == true)
    }

    func testDuoFoldPreservesLegacyAnswers() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["FUGUE_TEST_DUO_POSES"] == "1")
        let app = try launch()
        let window = app.windows.firstMatch
        XCTAssertEqual(window.horizontalSizeClass, .compact)
        app.buttons["inbox.archive"].tap()
        app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "访谈笔记对比")).firstMatch.tap()
        let first = app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH %@ OR (identifier == %@ AND value BEGINSWITH %@)", "按问题整理。", "reply.paragraph", "按问题整理。")).firstMatch
        let second = app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH %@ OR (identifier == %@ AND value BEGINSWITH %@)", "按主题整理。", "reply.paragraph", "按主题整理。")).firstMatch
        XCTAssertTrue(second.exists)
        XCTAssertTrue(first.exists)
        print("Duo comparison awaiting open")
        XCTAssertTrue(window.wait(for: \.horizontalSizeClass, toEqual: .regular, timeout: 90))
        XCTAssertTrue(first.waitForExistence(timeout: 5))
        XCTAssertTrue(second.exists)
        print("Duo comparison awaiting closed")
        XCTAssertTrue(window.wait(for: \.horizontalSizeClass, toEqual: .compact, timeout: 90))
        XCTAssertTrue(second.exists)
        XCTAssertTrue(first.exists)
    }

    func testWidePhoneHistorySwitchesChatsWithoutMixingDrafts() throws {
        let app = try launch()
        let window = app.windows.firstMatch
        try XCTSkipUnless(window.horizontalSizeClass == .regular && window.verticalSizeClass == .regular
                          && window.frame.width >= 800, "Requires a wide, unfolded phone.")
        let a = "访谈笔记对比"
        let history = app.descendants(matching: .any).matching(identifier: "chat.history.list").firstMatch
        let input = app.descendants(matching: .any).matching(identifier: "chatComposer.input").firstMatch
        XCTAssertTrue(history.waitForExistence(timeout: 5))
        XCTAssertLessThanOrEqual(history.frame.maxX, input.frame.minX)

        func select(_ title: String) {
            let row = history.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", title)).firstMatch
            XCTAssertTrue(row.waitForExistence(timeout: 5), app.debugDescription)
            row.tap()
        }
        select(a)
        input.tap()
        input.typeText("71942")
        XCTAssertEqual(input.value as? String, "71942")
        app.buttons["workspace.history.newChat"].tap()
        XCTAssertNotEqual(input.value as? String, "71942")
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
        input.typeText("82653")
        app.buttons["chatComposer.dismissKeyboard"].tap()
        select(a)
        XCTAssertEqual(input.value as? String, "71942")
        select("82653")
        XCTAssertEqual(input.value as? String, "82653")
    }

    func testDuoConversationAndFriendColumnsRetainDraftAcrossFolding() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["FUGUE_TEST_DUO_POSES"] == "1")
        let app = try launch(["-ui-test-personas"])
        let window = app.windows.firstMatch
        let history = app.collectionViews["chat.history.list"]
        let friends = app.collectionViews["friends.chatList"]
        let input = app.descendants(matching: .any).matching(identifier: "chatComposer.input").firstMatch
        let conversationTab = wideTab("对话", id: "workspace.tab.conversation", in: app)
        let friendsTab = wideTab("好友", id: "workspace.tab.friends", in: app)

        func checkColumns(_ list: XCUIElement) {
            XCTAssertTrue(list.waitForExistence(timeout: 5), app.debugDescription)
            XCTAssertTrue(input.waitForExistence(timeout: 5))
            XCTAssertLessThanOrEqual(list.frame.maxX, input.frame.minX)
            XCTAssertEqual(list.frame.width, (window.frame.width - 1) / 3, accuracy: 1)
            print("Duo pane frames window=\(window.frame) list=\(list.frame) composer=\(input.frame)")
            let shot = XCTAttachment(screenshot: app.screenshot())
            shot.name = list.identifier
            shot.lifetime = .keepAlways
            add(shot)
        }

        XCTAssertEqual(window.horizontalSizeClass, .regular)
        checkColumns(history)
        let conversationWidth = history.frame.width
        app.buttons["workspace.history.newChat"].tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
        input.typeText("71942")
        app.buttons["chatComposer.dismissKeyboard"].tap()
        friendsTab.tap()
        let persona = friends.buttons["林舟"]
        XCTAssertTrue(persona.waitForExistence(timeout: 5), app.debugDescription)
        persona.tap()
        checkColumns(friends)
        XCTAssertEqual(friends.frame.width, conversationWidth, accuracy: 2)
        input.tap()
        input.typeText("82653")
        app.buttons["chatComposer.dismissKeyboard"].tap()

        conversationTab.tap()
        XCTAssertTrue(history.waitForExistence(timeout: 5))
        XCTAssertEqual(input.value as? String, "71942")
        friendsTab.tap()
        XCTAssertTrue(friends.waitForExistence(timeout: 5))
        XCTAssertEqual(input.value as? String, "82653")
        input.tap()
        app.typeText("0")
        let beforeFold = try XCTUnwrap(input.value as? String)
        XCTAssertEqual(beforeFold.replacingOccurrences(of: "0", with: ""), "82653")
        XCTAssertEqual(beforeFold.count, 6)
        print("Duo friend draft awaiting closed")
        XCTAssertTrue(window.wait(for: \.horizontalSizeClass, toEqual: .compact, timeout: 90))
        XCTAssertTrue(friends.waitForNonExistence(timeout: 5))
        XCTAssertEqual(input.value as? String, beforeFold)
        app.typeText("1")
        let afterFold = beforeFold.replacingOccurrences(of: "0", with: "01")
        XCTAssertEqual(input.value as? String, afterFold)
        print("Duo friend draft awaiting open")
        XCTAssertTrue(window.wait(for: \.horizontalSizeClass, toEqual: .regular, timeout: 90))
        checkColumns(friends)
        XCTAssertEqual(input.value as? String, afterFold)

        // Finish the keyboard transition on the unfolded display before
        // handing the simulator to the next test.
        let dismiss = app.buttons["chatComposer.dismissKeyboard"]
        XCTAssertTrue(dismiss.wait(for: \.isHittable, toEqual: true, timeout: 5))
        dismiss.tap()
        XCTAssertTrue(dismiss.waitForNonExistence(timeout: 5))
        XCTAssertEqual(input.value as? String, afterFold)
    }

    func testWelcomeExamplesExpandAndFillAnUnsentQuestion() throws {
        let app = try launch(["-iosbox.pref.simpleDailyMode", "NO"])
        try XCTSkipUnless(app.windows.firstMatch.horizontalSizeClass == .compact)
        app.buttons["inbox.newQuestion"].tap()
        let keyboard = app.keyboards.firstMatch
        XCTAssertTrue(keyboard.waitForExistence(timeout: 5))
        let more = app.buttons["chat.welcome.more"]
        let explain = app.buttons["用通俗的话解释这段文字"]
        let polish = app.buttons["帮我润色这段文字，保留原意"]
        XCTAssertTrue(more.waitForExistence(timeout: 5))
        XCTAssertTrue(explain.isHittable)
        XCTAssertFalse(polish.exists)
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "Compact welcome examples"
        shot.lifetime = .keepAlways
        add(shot)
        more.tap()
        XCTAssertTrue(keyboard.waitForNonExistence(timeout: 5))
        XCTAssertTrue(polish.waitForExistence(timeout: 5))
        let example = polish.label
        polish.tap()
        XCTAssertTrue(keyboard.waitForExistence(timeout: 5))
        let input = app.descendants(matching: .any).matching(identifier: "chatComposer.input").firstMatch
        XCTAssertEqual(input.value as? String, example)
        XCTAssertFalse(app.staticTexts[example].exists)
    }

    func testResumeAndNewQuestionKeepIndependentDrafts() throws {
        let app = try launch()
        let resume = app.buttons["inbox.resume"]
        let recent = app.buttons["inbox.resumeRecent"]
        let newQuestion = app.buttons["inbox.newQuestion"]
        let input = app.descendants(matching: .any).matching(identifier: "chatComposer.input").firstMatch
        let original = "帮我把这份走访笔记整理成三个要点。"
        let allDrafts = app.buttons["inbox.allDrafts"]
        XCTAssertTrue(resume.label.contains(original))
        XCTAssertFalse(allDrafts.exists)
        XCTAssertTrue(recent.waitForExistence(timeout: 5))
        XCTAssertTrue(recent.label.contains("继续最近对话"), recent.label)
        XCTAssertFalse(recent.label.contains(original))
        XCTAssertEqual(app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "inbox.recent.")).count, 3)
        let group = app.buttons.matching(NSPredicate(
            format: "identifier BEGINSWITH %@ AND label CONTAINS %@", "inbox.recent.", "读书小组"
        )).firstMatch
        XCTAssertTrue(group.label.contains("群聊"), group.label)
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "iPhone conversation inbox"
        shot.lifetime = .keepAlways
        add(shot)

        recent.tap()
        XCTAssertTrue(input.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertNotEqual(input.value as? String, original)
        goBack(in: app)

        resume.tap()
        XCTAssertTrue(input.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertTrue(app.navigationBars["继续草稿"].waitForExistence(timeout: 5))
        XCTAssertEqual(input.value as? String, original)
        goBack(in: app)
        newQuestion.tap()
        XCTAssertTrue(input.waitForExistence(timeout: 5))
        XCTAssertNotEqual(input.value as? String, original)
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
        input.typeText("An independent question")
        goBack(in: app)
        XCTAssertTrue(resume.waitForExistence(timeout: 5))
        XCTAssertTrue(resume.label.contains("An independent question"), resume.label)
        XCTAssertTrue(allDrafts.waitForExistence(timeout: 5))
        allDrafts.tap()
        let rows = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "inbox.draft."))
        XCTAssertTrue(rows.element(boundBy: 1).waitForExistence(timeout: 5))
        XCTAssertTrue(rows.element(boundBy: 0).label.contains("An independent question"))
        XCTAssertTrue(rows.element(boundBy: 1).label.contains(original))
        rows.element(boundBy: 1).tap()
        XCTAssertTrue(input.waitForExistence(timeout: 5))
        XCTAssertEqual(input.value as? String, original)
        goBack(in: app)
        app.buttons["inbox.archive"].tap()
        let old = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", original)).firstMatch
        XCTAssertTrue(old.waitForExistence(timeout: 5))
        old.tap()
        XCTAssertEqual(input.value as? String, original)
    }

    func testHistoricalRoundtableOpensFromArchiveAndExportsWithoutComposer() throws {
        let orientation = XCUIDevice.shared.orientation
        XCUIDevice.shared.orientation = .portrait
        defer { XCUIDevice.shared.orientation = orientation }
        let app = try launch()
        try XCTSkipUnless(app.windows.firstMatch.horizontalSizeClass == .compact,
                          "Requires an iPhone with compact width in portrait.")
        app.buttons["inbox.archive"].tap()
        let chat = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "读书小组")).firstMatch
        for _ in 0..<3 where !chat.isHittable { app.swipeUp() }
        XCTAssertTrue(chat.isHittable, app.debugDescription)
        chat.tap()
        XCTAssertTrue(app.staticTexts["历史圆桌 · 只读"].waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertTrue(app.staticTexts["chat.archivedRoundtable"].exists)
        let original = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "从哪一章开始？")).firstMatch
        XCTAssertTrue(original.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertFalse(app.descendants(matching: .any).matching(identifier: "chatComposer.input").firstMatch.exists)
        XCTAssertFalse(app.buttons["chatComposer.send"].exists)

        app.buttons["更多操作"].tap()
        XCTAssertFalse(app.buttons["配置圆桌群聊角色"].exists)
        app.buttons["分享与导出"].tap()
        let export = app.navigationBars["分享与导出"]
        XCTAssertTrue(export.waitForExistence(timeout: 6), app.debugDescription)
        for format in ["Markdown", "PDF"] {
            let choice = app.buttons[format].firstMatch
            XCTAssertTrue(choice.exists, app.debugDescription)
            choice.tap()
            app.buttons["预览导出文件"].tap()
            XCTAssertTrue(app.navigationBars["导出预览"].waitForExistence(timeout: 8), app.debugDescription)
            XCTAssertTrue(app.buttons["分享"].exists)
            goBack(in: app)
            XCTAssertTrue(export.waitForExistence(timeout: 5), app.debugDescription)
        }
    }

    func testBatchExportPreviewsBeforeShowingShareAction() throws {
        let app = try launch()
        app.buttons["inbox.archive"].tap()
        let manage = app.buttons["批量管理"]
        let filters = app.scrollViews.containing(.button, identifier: "全部").firstMatch
        for _ in 0..<3 where !manage.isHittable && filters.exists { filters.swipeLeft() }
        XCTAssertTrue(manage.isHittable, app.debugDescription)
        manage.tap()
        let row = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "访谈笔记对比")).firstMatch
        for _ in 0..<3 where !row.isHittable { app.swipeUp() }
        row.tap()
        app.buttons["批量导出"].tap()
        app.buttons["导出为 Markdown"].tap()
        XCTAssertTrue(app.navigationBars["批量导出"].waitForExistence(timeout: 5))
        for name in ["思考过程", "系统提示词", "引文与来源"] {
            let row = app.switches[name].firstMatch
            let toggle = row.switches.firstMatch.exists ? row.switches.firstMatch : row
            XCTAssertEqual(toggle.value as? String, "0")
        }
        app.buttons["预览导出文件"].tap()
        XCTAssertTrue(app.navigationBars["导出预览"].waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertTrue(app.buttons["分享"].waitForExistence(timeout: 5))
    }

    func testToolsSearchAndLibraryUseTheInboxRoutes() throws {
        let app = try launch()
        app.buttons["inbox.attach"].tap()
        XCTAssertTrue(app.staticTexts["添加内容"].waitForExistence(timeout: 6), app.debugDescription)
        let closeTools = app.buttons["收起工具面板"]
        if closeTools.isHittable { closeTools.tap() }
        goBack(in: app)
        app.buttons["inbox.search"].tap()
        let search = app.searchFields.firstMatch
        XCTAssertTrue(search.waitForExistence(timeout: 5))
        search.tap()
        search.typeText("访谈笔记对比")
        let hit = app.buttons["打开对话"]
        XCTAssertTrue(hit.waitForExistence(timeout: 6), app.debugDescription)
        hit.tap()
        XCTAssertTrue(app.staticTexts["怎样让一份访谈笔记更容易复用？"].waitForExistence(timeout: 6), app.debugDescription)
        goBack(in: app)
        XCTAssertTrue(search.waitForExistence(timeout: 5))
        if app.navigationBars.buttons["关闭"].isHittable { app.navigationBars.buttons["关闭"].tap() }
        let library = app.buttons["workspace.tab.library"]
        if !library.isHittable { goBack(in: app) }
        library.tap()
        XCTAssertTrue(app.navigationBars["资料库"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["workspace.workshop.books"].exists)
        // Friends have their own tab, so the library no longer repeats that entry.
        XCTAssertFalse(app.buttons["workspace.workshop.friends"].exists)
        for id in ["workspace.workshop.presets", "friends.coach", "friends.roundtables"] {
            XCTAssertFalse(app.buttons[id].exists)
        }
        let libraryShot = XCTAttachment(screenshot: app.screenshot())
        libraryShot.name = "iPhone library"
        libraryShot.lifetime = .keepAlways
        add(libraryShot)
        app.buttons["workspace.workshop.books"].tap()
        XCTAssertTrue(app.navigationBars["书架"].waitForExistence(timeout: 5))
    }

    func testEmptyEnglishInboxDoesNotCreateAnUntouchedDraft() throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .phone)
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-ui-test-model-picker", "-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launch()
        let empty = app.staticTexts["No conversations yet"]
        XCTAssertTrue(empty.waitForExistence(timeout: 5))
        XCTAssertEqual(app.buttons["workspace.tab.friends"].label, "Friends")
        XCTAssertEqual(app.buttons["workspace.tab.library"].label, "Library")
        app.buttons["inbox.newQuestion"].tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
        goBack(in: app)
        XCTAssertTrue(empty.waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["inbox.resume"].exists)
    }

    func testLargeTextKeepsInboxActionsReachableInDarkMode() throws {
        let app = try launch(["-ui-test-dark-appearance", "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityL"])
        let screenshot = app.screenshot()
        let shot = XCTAttachment(screenshot: screenshot)
        shot.name = "iPhone inbox in dark mode with large text"
        shot.lifetime = .keepAlways
        add(shot)
        XCTAssertTrue(hasDarkCanvas(screenshot), "The visible inbox background should use the dark color scheme.")
        for id in [
            "inbox.search",
            "inbox.resume",
            "inbox.attach",
            "inbox.newQuestion",
            "workspace.tab.conversation",
            "workspace.tab.friends",
            "workspace.tab.library"
        ] {
            let control = app.buttons[id]
            XCTAssertTrue(control.isHittable, id)
            // Accessibility returns screen coordinates after a floating-point transform.
            XCTAssertGreaterThanOrEqual(min(control.frame.height, control.frame.width) + 0.000001, 44, id)
        }
    }

    func testFriendsTabSitsBetweenConversationAndLibraryAndRoutesToChat() throws {
        let app = try launch(["-ui-test-personas"])
        let conversationTab = app.buttons["workspace.tab.conversation"]
        let friendsTab = app.buttons["workspace.tab.friends"]
        let libraryTab = app.buttons["workspace.tab.library"]

        // The inbox can be ready one accessibility snapshot before the native tab bar.
        // Wait for all three controls together before checking their order and routing.
        let tabs = [conversationTab, friendsTab, libraryTab]
        let ready = NSPredicate { _, _ in
            tabs.allSatisfy { $0.exists && $0.isHittable && !$0.frame.isEmpty }
        }
        wait(for: [XCTNSPredicateExpectation(predicate: ready, object: nil)], timeout: 8)
        XCTAssertTrue(conversationTab.isHittable, app.debugDescription)
        XCTAssertTrue(friendsTab.isHittable, app.debugDescription)
        XCTAssertTrue(libraryTab.isHittable, app.debugDescription)
        XCTAssertEqual(friendsTab.label, "好友")
        if abs(conversationTab.frame.midY - libraryTab.frame.midY) > abs(conversationTab.frame.midX - libraryTab.frame.midX) {
            XCTAssertLessThan(conversationTab.frame.midY, friendsTab.frame.midY)
            XCTAssertLessThan(friendsTab.frame.midY, libraryTab.frame.midY)
        } else {
            XCTAssertLessThan(conversationTab.frame.midX, friendsTab.frame.midX)
            XCTAssertLessThan(friendsTab.frame.midX, libraryTab.frame.midX)
        }

        friendsTab.tap()
        XCTAssertTrue(app.navigationBars["好友"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["friends.addMenu"].exists)
        XCTAssertTrue(app.buttons["林舟"].waitForExistence(timeout: 5), app.debugDescription)
        let bookFriend = app.buttons.matching(
            NSPredicate(format: "label CONTAINS %@ AND label CONTAINS %@", "旅人", "山路手记")
        ).firstMatch
        XCTAssertTrue(bookFriend.exists, app.debugDescription)

        let friendsShot = XCTAttachment(screenshot: app.screenshot())
        friendsShot.name = "iPhone friends tab"
        friendsShot.lifetime = .keepAlways
        add(friendsShot)

        app.buttons["与 林舟 私聊"].tap()
        let input = app.descendants(matching: .any).matching(identifier: "chatComposer.input").firstMatch
        XCTAssertTrue(input.waitForExistence(timeout: 6), app.debugDescription)
    }

    private func hasDarkCanvas(_ screenshot: XCUIScreenshot) -> Bool {
        guard let image = screenshot.image.cgImage,
              let margin = image.cropping(to: CGRect(x: image.width / 100, y: image.height / 2, width: 1, height: 1)),
              let context = CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 1,
                                      space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue),
              let pixel = context.data else { return false }
        context.draw(margin, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        return pixel.load(as: UInt8.self) < 85
    }
}
