import XCTest

@MainActor
final class PadWorkspaceLayoutTests: XCTestCase {
    private let app = XCUIApplication()

    override func setUpWithError() throws {
        try super.setUpWithError()
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .pad)
        continueAfterFailure = false
        let original = XCUIDevice.shared.orientation
        XCUIDevice.shared.orientation = .landscapeLeft
        addTeardownBlock { @MainActor in XCUIDevice.shared.orientation = original }
    }

    private func launch(_ arguments: [String] = []) {
        app.launchArguments = ["-ui-test-workspaces", "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN",
                               "-iosbox.pad.workspaceExpanded", "YES"] + arguments
        app.launch()
    }

    private var input: XCUIElement {
        app.descendants(matching: .any).matching(identifier: "chatComposer.input").firstMatch
    }

    private func openChat(_ title: String) {
        let history = app.collectionViews["chat.history.list"]
        let row = history.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", title)).firstMatch
        for _ in 0..<4 where !row.isHittable { history.swipeUp() }
        row.tap()
    }

    func testBothSearchEntrypointsResumeMatchingDraft() {
        launch()
        let title = "帮我把这份走访笔记整理成三个要点。"
        let matches = NSPredicate(format: "label CONTAINS %@", title)
        XCTAssertTrue(input.waitForExistence(timeout: 6))
        app.buttons["workspace.commandPalette"].tap()
        let query = app.textFields["commandPalette.search"]
        query.tap()
        query.typeText("三个要点")
        let paletteRow = app.buttons.matching(NSPredicate(
            format: "identifier BEGINSWITH %@ AND label CONTAINS %@ AND label CONTAINS %@",
            "commandPalette.conversation.", title, "草稿"
        )).firstMatch
        XCTAssertTrue(paletteRow.waitForExistence(timeout: 5))
        paletteRow.tap()
        XCTAssertTrue(query.waitForNonExistence(timeout: 5))
        app.typeText(" A")
        XCTAssertTrue((input.value as? String)?.contains(" A") == true)

        let search = app.searchFields["搜索对话与书架"]
        search.tap()
        search.typeText("三个要点")
        let result = app.collectionViews["chat.history.list"].buttons.matching(matches).firstMatch
        XCTAssertTrue(result.waitForExistence(timeout: 6))
        result.tap()
        app.typeText(" B")
        XCTAssertTrue((input.value as? String)?.contains(" B") == true)
    }

    func testQuickJumpReturnOpensUniqueDraftResult() {
        launch()
        app.buttons["workspace.commandPalette"].tap()
        let query = app.textFields["commandPalette.search"]
        XCTAssertTrue(query.waitForExistence(timeout: 5))
        query.tap()
        query.typeText("三个要点")
        query.typeText("\n")
        XCTAssertTrue(query.waitForNonExistence(timeout: 5))
        app.typeText(" Return")
        XCTAssertTrue((input.value as? String)?.contains(" Return") == true)
    }

    func testPortraitInspectorLeavesAUsableConversation() {
        launch()
        openChat("访谈笔记对比")
        app.buttons["chat.inspector"].tap()
        XCUIDevice.shared.orientation = .portrait
        let inspector = app.navigationBars["会话检视器"]
        XCTAssertTrue(inspector.waitForExistence(timeout: 6))
        inspector.buttons["完成"].tap()
        XCTAssertTrue(inspector.waitForNonExistence(timeout: 6))
        XCTAssertTrue(input.isHittable)
        XCTAssertGreaterThan(input.frame.width, 220)
        XCTAssertFalse(app.descendants(matching: .any)["chat.inspectorPanel"].exists)
    }

    func testReadingCodePreviewUsesCurrentWidthAfterRotation() {
        launch(["-ui-test-reading-code-preview"])
        openChat("山路手记")
        let preview = app.buttons["预览"].firstMatch
        let dockedClose = app.buttons["artifact.docked.close"]
        let sheetClose = app.navigationBars["HTML"].buttons["关闭"]
        for orientation in [UIDeviceOrientation.landscapeLeft, .portrait, .landscapeLeft] {
            XCUIDevice.shared.orientation = orientation
            XCTAssertTrue(preview.wait(for: \.isHittable, toEqual: true, timeout: 8))
            let stage = app.navigationBars["山路手记"]
            XCTAssertTrue(stage.exists)
            let close = stage.frame.width >= 880 ? dockedClose : sheetClose
            preview.tap()
            XCTAssertTrue(close.wait(for: \.isHittable, toEqual: true, timeout: 6))
            close.tap()
            XCTAssertTrue(close.waitForNonExistence(timeout: 6))
        }
    }

    func testAppearanceSurvivesRotation() {
        launch()
        app.openWorkspaceSettings()
        app.collectionViews["settings.providerList"].buttons["阅读与交互偏好"].tap()
        let form = app.collectionViews["settings.appearance.form"]
        XCTAssertTrue(form.waitForExistence(timeout: 5))
        for orientation in [UIDeviceOrientation.portrait, .landscapeLeft] {
            XCUIDevice.shared.orientation = orientation
            let typeface = form.switches["长文与回复使用人文衬线体"].firstMatch
            XCTAssertTrue(typeface.wait(for: \.isHittable, toEqual: true, timeout: 6), app.debugDescription)
            XCTAssertTrue(app.navigationBars["阅读与交互偏好"].exists)
        }
    }

    func testFilteredFriendsAndBookProgressFromWorkshop() {
        launch(["-ui-test-personas", "-iosbox.pref.simpleDailyMode", "NO"])
        app.openWorkspaceLibrary()
        app.selectWorkshopSection("好友")
        let search = app.searchFields["搜索好友或书名"]
        XCTAssertTrue(search.waitForExistence(timeout: 5))
        app.buttons["林舟"].tap()
        search.tap()
        search.typeText("zzmissing")
        let clear = app.buttons["清除搜索"]
        XCTAssertTrue(clear.waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["与 林舟 私聊"].exists)
        clear.tap()
        XCTAssertTrue(app.buttons["与 林舟 私聊"].waitForExistence(timeout: 5))
        app.openWorkspaceLibrary()
        app.selectWorkshopSection("书架")
        XCTAssertTrue(app.buttons["开始阅读《山路手记》"].waitForExistence(timeout: 5))
        XCTAssertEqual(app.buttons["workspace.workshop.resumeReading"].label, "打开共读对话")
    }

    func testWorkshopTasksAndComparisonRecords() {
        launch(["-ui-test-personas", "-ui-test-source-layout", "-ui-test-model-details", "-iosbox.pref.simpleDailyMode", "NO"])
        app.openWorkspaceLibrary()
        app.buttons["workshop.actions"].tap()
        app.buttons["用一组资料新建对话"].tap()
        XCTAssertTrue(app.navigationBars["用一组资料新建对话"].waitForExistence(timeout: 6))
        app.buttons["取消"].tap()
        openChat("访谈笔记对比")
        app.navigationBars.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "访谈笔记对比")).firstMatch.tap()
        let records = app.buttons["模型对比记录"]
        XCTAssertTrue(records.waitForExistence(timeout: 5))
        records.tap()
        XCTAssertTrue(app.navigationBars["模型对比记录"].waitForExistence(timeout: 5))
    }

    func testHomeSampleAndAccessibleReadingMenu() {
        launch(["-ui-test-empty-workspace", "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityL"])
        let sample = app.buttons["library.sample"]
        for _ in 0..<4 where !sample.isHittable { app.swipeUp() }
        sample.tap()
        XCTAssertTrue(app.staticTexts["reading.location"].waitForExistence(timeout: 5))
        XCUIDevice.shared.orientation = .portrait
        let menu = app.buttons["reading.layoutMode"]
        XCTAssertTrue(menu.waitForExistence(timeout: 5))
        menu.tap()
        app.buttons["沉浸阅读"].firstMatch.tap()
        XCTAssertTrue(input.waitForNonExistence(timeout: 5))
        let modelButtons = app.buttons.matching(identifier: "chatComposer.model")
        XCTAssertEqual(modelButtons.count, 1)
        XCTAssertTrue(modelButtons.element.isHittable)
    }

    func testDockedInspectorSwitchesOverviewOutlineAndSettingsTabs() {
        launch(["-ui-test-source-layout", "-iosbox.pref.simpleDailyMode", "NO"])
        openChat("山路手记")

        let navigationBar = app.navigationBars["山路手记"]
        let inspectorToggle = navigationBar.buttons["chat.inspector"]
        let more = navigationBar.buttons["更多操作"]
        XCTAssertTrue(inspectorToggle.waitForExistence(timeout: 6), app.debugDescription)
        XCTAssertTrue(more.isHittable)
        for button in [inspectorToggle, more] {
            XCTAssertGreaterThanOrEqual(button.frame.width, 43.5)
            XCTAssertGreaterThanOrEqual(button.frame.height, 43.5)
        }
        XCTAssertLessThanOrEqual(inspectorToggle.frame.maxX, more.frame.minX + 0.5)
        inspectorToggle.tap()

        let panel = app.descendants(matching: .any)["chat.inspectorPanel"]
        XCTAssertTrue(panel.waitForExistence(timeout: 6), app.debugDescription)
        XCTAssertTrue(inspectorToggle.isSelected)

        // Default tab is Overview
        let outlineTab = panel.buttons["目录"]
        let settingsTab = panel.buttons["参数"]
        XCTAssertTrue(outlineTab.waitForExistence(timeout: 4), app.debugDescription)
        XCTAssertTrue(settingsTab.exists, app.debugDescription)

        // Outline tab: question list + in-conversation search
        outlineTab.tap()
        XCTAssertTrue(panel.staticTexts["第 1 问"].waitForExistence(timeout: 5), app.debugDescription)
        let searchField = panel.textFields["在当前会话中搜索"]
        XCTAssertTrue(searchField.waitForExistence(timeout: 5), app.debugDescription)
        searchField.tap()
        searchField.typeText("雨后")
        XCTAssertTrue(
            panel.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "匹配结果")).firstMatch.waitForExistence(timeout: 5),
            app.debugDescription
        )
        let clearSearch = panel.buttons["清除搜索"]
        if clearSearch.waitForExistence(timeout: 3) {
            clearSearch.tap()
        }
        XCTAssertTrue(panel.staticTexts["第 1 问"].waitForExistence(timeout: 5), app.debugDescription)

        // Settings tab: inline system prompt + custom temperature toggle
        settingsTab.tap()
        XCTAssertTrue(panel.staticTexts["系统提示词 (System Prompt)"].waitForExistence(timeout: 5), app.debugDescription)
        let tempSwitch = panel.switches["自定义温度 (Temperature)"].firstMatch
        XCTAssertTrue(tempSwitch.waitForExistence(timeout: 5), app.debugDescription)
        let initialValue = tempSwitch.value as? String
        tempSwitch.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)).tap()
        XCTAssertNotEqual(tempSwitch.value as? String, initialValue)

        // Close docked inspector
        panel.buttons["关闭"].tap()
        XCTAssertTrue(panel.waitForNonExistence(timeout: 5))
        XCTAssertFalse(inspectorToggle.isSelected)
    }

    func testSettingsDirectorySearchAndScopedToolbarActions() {
        launch(["-iosbox.pref.simpleDailyMode", "NO"])
        app.openWorkspaceSettings()

        // Outer chat sidebar auto-collapses so Settings uses clean 2-column layout with compact space switcher
        XCTAssertFalse(app.collectionViews["chat.history.list"].isHittable)
        XCTAssertTrue(app.buttons["pad.compact.spaceMenu"].waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertTrue(app.buttons["手动添加服务商"].waitForExistence(timeout: 5), app.debugDescription)

        // Search field stays strictly scoped within the left directory column
        let search = app.searchFields["搜索设置或服务商"]
        XCTAssertTrue(search.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertLessThan(search.frame.maxX, app.frame.midX, "Settings directory search bar should stay within left directory column")

        search.tap()
        search.typeText("WebDAV")
        let directory = app.collectionViews["settings.providerList"]
        let webDAVRow = directory.buttons["settings.webDAV"]
        XCTAssertTrue(webDAVRow.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertFalse(directory.buttons["阅读与交互偏好"].exists)

        // Selecting a non-provider setting hides provider-specific toolbar buttons
        webDAVRow.tap()
        XCTAssertTrue(app.navigationBars["WebDAV 加密云同步"].waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertFalse(app.buttons["手动添加服务商"].exists)
    }

    func testLargeBookshelfScrollAndSearch() {
        launch(["-ui-test-large-bookshelf", "-iosbox.pref.simpleDailyMode", "NO"])
        let shelf = app.buttons["pad.space.bookshelf"]
        if !shelf.isHittable { app.expandPadWorkspacesIfNeeded() }
        let start = ContinuousClock.now
        shelf.tap()
        let search = app.searchFields["搜索书名或章节"]
        XCTAssertTrue(search.waitForExistence(timeout: 15))
        let scrollStart = ContinuousClock.now
        let from = app.coordinate(withNormalizedOffset: CGVector(dx: 0.76, dy: 0.82))
        let to = app.coordinate(withNormalizedOffset: CGVector(dx: 0.76, dy: 0.34))
        from.press(forDuration: 0.1, thenDragTo: to)
        to.press(forDuration: 0.1, thenDragTo: from)
        search.tap()
        let searchStart = ContinuousClock.now
        search.typeText("fixture 407")
        XCTAssertTrue(app.buttons["继续阅读《Shelf fixture 407》"].waitForExistence(timeout: 10))
        print("Large shelf (512 books): open \(start.duration(to: scrollStart)), scroll and focus \(scrollStart.duration(to: searchStart)), search \(searchStart.duration(to: .now))")
    }

    func testBookshelfFilterSortAndListLayoutToggle() {
        launch([
            "-ui-test-source-layout",
            "-iosbox.pref.simpleDailyMode", "NO"
        ])
        let shelfSpace = app.buttons["pad.space.bookshelf"]
        if !shelfSpace.isHittable { app.expandPadWorkspacesIfNeeded() }
        shelfSpace.tap()
        XCTAssertTrue(app.navigationBars["书架"].waitForExistence(timeout: 6), app.debugDescription)

        // Ensure we start from grid view if a previous run left list view active
        let resetToGrid = app.buttons["切换为网格视图"]
        if resetToGrid.exists && resetToGrid.isHittable {
            resetToGrid.tap()
        }

        // Filter pills: "阅读中" shows empty state when no book has saved reading progress; "显示全部" restores
        let inProgressFilter = app.buttons["阅读中"]
        XCTAssertTrue(inProgressFilter.waitForExistence(timeout: 5), app.debugDescription)
        inProgressFilter.tap()
        XCTAssertTrue(app.staticTexts["当前筛选下暂无书籍"].waitForExistence(timeout: 5), app.debugDescription)
        let showAll = app.buttons["显示全部"]
        XCTAssertTrue(showAll.waitForExistence(timeout: 5), app.debugDescription)
        showAll.tap()
        XCTAssertTrue(app.buttons["开始阅读《山路手记》"].waitForExistence(timeout: 5), app.debugDescription)

        // Sort menu switches sort mode
        let sortMenu = app.buttons["排序方式"]
        XCTAssertTrue(sortMenu.waitForExistence(timeout: 5), app.debugDescription)
        sortMenu.tap()
        let byTitle = app.buttons["按书名"]
        XCTAssertTrue(byTitle.waitForExistence(timeout: 5), app.debugDescription)
        byTitle.tap()

        // Toggle grid -> list -> grid
        let toList = app.buttons["切换为列表视图"]
        XCTAssertTrue(toList.waitForExistence(timeout: 5), app.debugDescription)
        toList.tap()
        let toGrid = app.buttons["切换为网格视图"]
        XCTAssertTrue(toGrid.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertTrue(app.staticTexts["山路手记"].exists)
        XCTAssertTrue(app.staticTexts["走访笔记"].exists)
        toGrid.tap()
        XCTAssertTrue(app.buttons["切换为列表视图"].waitForExistence(timeout: 5), app.debugDescription)
    }

    func testCommandPaletteSearchesQuickActionsFriendsAndSettings() {
        launch(["-ui-test-personas", "-iosbox.pref.simpleDailyMode", "NO"])
        XCTAssertTrue(input.waitForExistence(timeout: 6))

        app.buttons["workspace.commandPalette"].tap()
        let query = app.textFields["commandPalette.search"]
        XCTAssertTrue(query.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertTrue(app.staticTexts["↑↓ 选择"].exists)
        XCTAssertTrue(
            app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "切换边栏")).firstMatch.exists,
            app.debugDescription
        )

        // Quick actions remain searchable when filtering
        query.tap()
        query.typeText("检视器")
        XCTAssertTrue(app.staticTexts["快捷操作"].waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertTrue(
            app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "会话检视器")).firstMatch.waitForExistence(timeout: 5),
            app.debugDescription
        )

        // Search friend persona
        app.buttons["清除搜索"].tap()
        query.typeText("林舟")
        XCTAssertTrue(app.staticTexts["好友"].waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertTrue(app.staticTexts["林舟"].waitForExistence(timeout: 5), app.debugDescription)

        // Search settings shortcut and deep-link directly to WebDAV settings
        app.buttons["清除搜索"].tap()
        query.typeText("WebDAV")
        let webDAVJump = app.buttons["WebDAV 加密云同步"]
        XCTAssertTrue(webDAVJump.waitForExistence(timeout: 5), app.debugDescription)
        webDAVJump.tap()
        XCTAssertTrue(query.waitForNonExistence(timeout: 5))
        XCTAssertTrue(app.navigationBars["WebDAV 加密云同步"].waitForExistence(timeout: 6), app.debugDescription)
    }

    func testComposerPadPopoverAndCompactSpaceSwitcher() {
        launch(["-ui-test-personas", "-iosbox.pref.simpleDailyMode", "NO"])
        openChat("访谈笔记对比")

        // iPad "+" opens anchored popover with full settings row and unique close button
        let addBtn = app.buttons["添加附件与能力"]
        XCTAssertTrue(addBtn.waitForExistence(timeout: 6), app.debugDescription)
        addBtn.tap()
        XCTAssertTrue(app.staticTexts["添加内容"].waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertTrue(app.staticTexts["对话与发送设置"].exists)
        XCTAssertTrue(app.buttons["开始新话题"].isHittable, app.debugDescription)
        XCTAssertTrue(app.buttons["知识库"].isHittable, app.debugDescription)

        let closePopover = app.buttons["收起工具面板"]
        XCTAssertTrue(closePopover.isHittable, app.debugDescription)
        closePopover.tap()
        XCTAssertTrue(app.staticTexts["添加内容"].waitForNonExistence(timeout: 5))

        // Navigate via compact space switcher menu when sidebar is collapsed (Settings -> Bookshelf)
        app.openWorkspaceSettings()
        let spaceMenu = app.buttons["pad.compact.spaceMenu"]
        XCTAssertTrue(spaceMenu.waitForExistence(timeout: 5), app.debugDescription)
        spaceMenu.tap()
        let shelfOption = app.buttons["书架"].firstMatch
        XCTAssertTrue(shelfOption.waitForExistence(timeout: 5), app.debugDescription)
        shelfOption.tap()
        XCTAssertTrue(app.navigationBars["书架"].waitForExistence(timeout: 6), app.debugDescription)
    }

    func testMultiWindowPopOutEntrypointsInReadingAndBookshelf() {
        launch(["-ui-test-source-layout", "-iosbox.pref.simpleDailyMode", "NO"])
        openChat("山路手记")

        // Inline companion reader exposes the pop-out to Detached Reader Window button
        let popOutReader = app.buttons["reading.popOutWindow"]
        XCTAssertTrue(popOutReader.waitForExistence(timeout: 6), app.debugDescription)
        XCTAssertTrue(popOutReader.isHittable, app.debugDescription)

        // Bookshelf card menu exposes "在新窗口中打开阅读"
        let shelfSpace = app.buttons["pad.space.bookshelf"]
        if !shelfSpace.isHittable { app.expandPadWorkspacesIfNeeded() }
        shelfSpace.tap()
        XCTAssertTrue(app.navigationBars["书架"].waitForExistence(timeout: 6), app.debugDescription)
        let bookMenu = app.buttons["《山路手记》的书籍操作"].firstMatch
        XCTAssertTrue(bookMenu.waitForExistence(timeout: 5), app.debugDescription)
        bookMenu.tap()
        XCTAssertTrue(app.buttons["在新窗口中打开阅读"].waitForExistence(timeout: 5), app.debugDescription)
    }
}
