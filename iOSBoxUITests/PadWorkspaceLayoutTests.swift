import XCTest

@MainActor
final class PadWorkspaceLayoutTests: XCTestCase {
    private let app = XCUIApplication()

    override func setUp() async throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .pad)
        continueAfterFailure = false
        let original = XCUIDevice.shared.orientation
        XCUIDevice.shared.orientation = .landscapeLeft
        addTeardownBlock { @MainActor in XCUIDevice.shared.orientation = original }
    }

    private func launch(_ arguments: [String] = []) {
        app.launchArguments = ["-ui-test-workspaces", "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"] + arguments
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
        XCTAssertTrue(app.navigationBars["继续草稿"].waitForExistence(timeout: 5))
        app.buttons["workspace.commandPalette"].tap()
        let query = app.textFields["commandPalette.search"]
        query.tap()
        query.typeText("三个要点")
        let paletteRow = app.buttons.matching(NSPredicate(
            format: "identifier BEGINSWITH %@ AND label CONTAINS %@ AND label CONTAINS %@",
            "commandPalette.conversation.", title, "草稿"
        )).firstMatch
        XCTAssertTrue(paletteRow.waitForExistence(timeout: 5))
        // On iPad the keyboard can move the entire sheet after the first result appears.
        waitForSettledKeyboard(in: app, nextTo: paletteRow)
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

    func testReadingDividerBalancesChatAndResetsAfterDragging() {
        launch(["-ui-test-source-layout"])
        openChat("山路手记")
        let timeline = app.scrollViews["chat.timeline"]
        let divider = app.descendants(matching: .any).matching(
            NSPredicate(format: "label == %@", "调节原文与对话分栏宽度")
        ).firstMatch
        XCTAssertTrue(timeline.waitForExistence(timeout: 8))
        XCTAssertTrue(divider.wait(for: \.isHittable, toEqual: true, timeout: 8))
        // The reader scroll view can extend underneath the sidebar. Count only visible book space.
        let reader = app.scrollViews["reading.text"]
        XCTAssertTrue(reader.waitForExistence(timeout: 8))
        let history = app.collectionViews["chat.history.list"]
        let leftEdge = history.exists ? max(history.frame.maxX, reader.frame.minX) : reader.frame.minX
        let bookWidth = reader.frame.maxX - leftEdge
        let available = bookWidth + timeline.frame.width
        let original = timeline.frame.width
        XCTAssertGreaterThanOrEqual(bookWidth, 280)
        XCTAssertEqual(reader.frame.maxX, divider.frame.minX, accuracy: 1)
        XCTAssertEqual(timeline.frame.minX, divider.frame.maxX, accuracy: 1)
        XCTAssertGreaterThanOrEqual(original, min(available / 2, 540) - 1,
                                    "Book width \(bookWidth), divider \(divider.frame), chat \(timeline.frame)")
        XCTAssertLessThanOrEqual(original, available / 2 + 1)

        let handle = divider.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        handle.press(forDuration: 0.15, thenDragTo: handle.withOffset(CGVector(dx: 65, dy: 0)))
        let adjusted = timeline.frame.width
        XCTAssertEqual(original - adjusted, 65, accuracy: 3)
        XCUIDevice.shared.orientation = .portrait
        XCUIDevice.shared.orientation = .landscapeLeft
        XCTAssertTrue(divider.wait(for: \.isHittable, toEqual: true, timeout: 8))
        XCTAssertEqual(timeline.frame.width, adjusted, accuracy: 2)
        divider.doubleTap()
        XCTAssertEqual(timeline.frame.width, original, accuracy: 2)
        print("Reading split book=\(bookWidth), chat=\(original), dragged=\(adjusted), reset=\(timeline.frame.width)")
    }

    func testFocusReadingKeepsChapterAndRestoresSidebar() {
        launch(["-ui-test-source-layout"])
        openChat("山路手记")
        let focus = app.buttons["reading.focus"]
        let tools = app.buttons["reading.focus.tools"]
        let location = app.staticTexts["reading.location"]
        let history = app.collectionViews["chat.history.list"]
        XCTAssertTrue(focus.wait(for: \.isHittable, toEqual: true, timeout: 8))
        XCTAssertTrue(location.waitForExistence(timeout: 5))
        let chapter = location.label
        let hadSidebar = history.isHittable
        focus.tap()
        XCTAssertTrue(tools.wait(for: \.isHittable, toEqual: true, timeout: 5))
        XCTAssertTrue(history.wait(for: \.isHittable, toEqual: false, timeout: 5))
        XCTAssertEqual(location.label, chapter)
        XCTAssertTrue(input.isHittable)
        let snapshot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        snapshot.name = "Focused reading"
        snapshot.lifetime = .keepAlways
        add(snapshot)
        focus.tap()
        XCTAssertTrue(app.buttons["reading.typography"].wait(for: \.isHittable, toEqual: true, timeout: 5))
        XCTAssertTrue(history.wait(for: \.isHittable, toEqual: hadSidebar, timeout: 5))
        XCTAssertEqual(location.label, chapter)
    }

    func testWideLibraryPreviewQuotesWithoutOpeningSavedList() {
        launch(["-ui-test-source-layout", "-ui-test-saved-library"])
        app.openWorkspaceLibrary()
        let directory = app.buttons["library.saved.open"]
        let preview = app.buttons["library.preview.quote"].firstMatch
        XCTAssertTrue(directory.waitForExistence(timeout: 6))
        XCTAssertTrue(preview.wait(for: \.isHittable, toEqual: true, timeout: 6), app.debugDescription)
        XCTAssertGreaterThan(preview.frame.minX, directory.frame.maxX)
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = "Wide library preview"
        shot.lifetime = .keepAlways
        add(shot)
        preview.tap()
        XCTAssertTrue(app.staticTexts["chatComposer.quote"].waitForExistence(timeout: 7), app.debugDescription)
        XCTAssertTrue(input.isHittable)
    }

    func testReadingLayoutDescribesVisiblePanesAfterRotation() {
        launch(["-ui-test-source-layout"])
        openChat("山路手记")
        let layout = app.buttons["reading.layoutMode"]
        let timeline = app.scrollViews["chat.timeline"]
        for orientation in [UIDeviceOrientation.landscapeLeft, .portrait] {
            XCUIDevice.shared.orientation = orientation
            XCTAssertTrue(layout.wait(for: \.isHittable, toEqual: true, timeout: 8))
            XCTAssertTrue(timeline.waitForExistence(timeout: 6))
            // Compare against the actual regions, not an assumption about device orientation.
            let stacked = timeline.frame.contains(CGPoint(x: layout.frame.midX, y: timeline.frame.midY))
            XCTAssertEqual(layout.value as? String, stacked ? "上下分屏" : "左右分屏")
            if orientation == .portrait {
                let shot = XCTAttachment(screenshot: app.screenshot())
                shot.name = "Portrait reading split"
                shot.lifetime = .keepAlways
                add(shot)
            }
        }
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

    func testWorkshopOpensLibraryDiscussion() {
        launch(["-ui-test-personas", "-ui-test-source-layout", "-ui-test-model-details", "-iosbox.pref.simpleDailyMode", "NO"])
        app.openWorkspaceLibrary()
        app.buttons["library.addMenu"].tap()
        app.buttons["用一组资料新建对话"].tap()
        XCTAssertTrue(app.navigationBars["用一组资料新建对话"].waitForExistence(timeout: 6))
        app.buttons["取消"].tap()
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
        XCTAssertTrue(clearSearch.waitForExistence(timeout: 3))
        XCTAssertGreaterThanOrEqual(clearSearch.frame.width, 44)
        XCTAssertGreaterThanOrEqual(clearSearch.frame.height, 44)
        clearSearch.tap()
        XCTAssertTrue(panel.staticTexts["第 1 问"].waitForExistence(timeout: 5), app.debugDescription)

        // Settings tab: inline system prompt + custom temperature toggle
        settingsTab.tap()
        XCTAssertTrue(panel.staticTexts["系统提示词 (System Prompt)"].waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 6))
        let tempSwitch = panel.switches["自定义温度 (Temperature)"].firstMatch
        XCTAssertTrue(tempSwitch.waitForExistence(timeout: 5), app.debugDescription)
        let initialValue = tempSwitch.value as? String
        XCTAssertTrue(initialValue == "0" || initialValue == "1")
        // Resolve the actual switch after each layout change. In landscape the row and
        // the thumb have different activation points, and the slider changes list height.
        let isOn = initialValue == "1"
        for target in [!isOn, isOn] {
            let control = tempSwitch.switches.firstMatch
            let toggle = control.exists ? control : tempSwitch
            XCTAssertTrue(toggle.wait(for: \.isHittable, toEqual: true, timeout: 5))
            XCTAssertEqual(tempSwitch.value as? String, target ? "0" : "1")
            toggle.tap()
            let changed = NSPredicate(format: "value == %@", target ? "1" : "0")
            wait(for: [XCTNSPredicateExpectation(predicate: changed, object: tempSwitch)], timeout: 5)
            XCTAssertEqual(tempSwitch.value as? String, target ? "1" : "0")
            XCTAssertTrue(panel.staticTexts["Temperature"].wait(for: \.exists, toEqual: target, timeout: 5))
        }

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
        XCTAssertGreaterThanOrEqual(inProgressFilter.frame.height, 44)
        inProgressFilter.tap()
        XCTAssertTrue(app.staticTexts["当前筛选下暂无书籍"].waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertTrue(inProgressFilter.isSelected)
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
        XCTAssertEqual(sortMenu.value as? String, "按书名")
        XCTAssertGreaterThanOrEqual(sortMenu.frame.height, 44)
        let shelf = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shelf.name = "Sorted bookshelf"
        shelf.lifetime = .keepAlways
        add(shelf)

        // Toggle grid -> list -> grid
        let toList = app.buttons["切换为列表视图"]
        XCTAssertTrue(toList.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertGreaterThanOrEqual(toList.frame.height, 44)
        toList.tap()
        let toGrid = app.buttons["切换为网格视图"]
        XCTAssertTrue(toGrid.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertTrue(app.staticTexts["山路手记"].exists)
        XCTAssertTrue(app.staticTexts["走访笔记"].exists)
        toGrid.tap()
        XCTAssertTrue(app.buttons["切换为列表视图"].waitForExistence(timeout: 5), app.debugDescription)
    }

    func testBookshelfControlsAtLargeType() {
        launch(["-ui-test-source-layout", "-iosbox.pref.simpleDailyMode", "NO",
                "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityL"])
        let shelfSpace = app.buttons["pad.space.bookshelf"]
        if !shelfSpace.isHittable { app.expandPadWorkspacesIfNeeded() }
        shelfSpace.tap()
        XCTAssertTrue(app.navigationBars["书架"].waitForExistence(timeout: 6))
        let grid = app.buttons["切换为网格视图"]
        if grid.isHittable { grid.tap() }
        let filter = app.buttons["未开始"]
        let sort = app.buttons["排序方式"]
        let layout = app.buttons["切换为列表视图"]
        XCTAssertTrue(filter.wait(for: \.isHittable, toEqual: true, timeout: 6))
        XCTAssertTrue(sort.isHittable && layout.isHittable)
        XCTAssertFalse(filter.frame.intersects(sort.frame))
        XCTAssertFalse(sort.frame.intersects(layout.frame))
        filter.tap()
        XCTAssertTrue(filter.isSelected)
        let read = app.buttons["开始阅读《山路手记》"]
        XCTAssertTrue(read.waitForExistence(timeout: 5))
        if !read.isHittable { app.swipeUp() }
        XCTAssertTrue(read.isHittable)
        XCTAssertGreaterThanOrEqual(read.frame.height, 44)
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = "Large type bookshelf"
        shot.lifetime = .keepAlways
        add(shot)
    }

    func testCommandPaletteSearchesQuickActionsFriendsAndSettings() {
        launch(["-ui-test-personas", "-iosbox.pref.simpleDailyMode", "NO"])
        terminatePadAppBeforeRestoringOrientation(app)
        XCTAssertTrue(input.waitForExistence(timeout: 6))

        app.buttons["workspace.commandPalette"].tap()
        let query = app.textFields["commandPalette.search"]
        XCTAssertTrue(query.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertTrue(app.staticTexts["↑↓ 选择"].exists)
        let sidebar = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "切换边栏")).firstMatch
        // At accessibility text sizes the keyboard can leave room for only two actions.
        if !sidebar.isHittable {
            let results = app.collectionViews.containing(.staticText, identifier: "快捷操作").firstMatch
            XCTAssertTrue(results.waitForExistence(timeout: 5), app.debugDescription)
            let frame = results.frame
            let origin = app.coordinate(withNormalizedOffset: .zero)
            let lower = origin.withOffset(CGVector(dx: frame.midX, dy: frame.midY + frame.height * 0.26))
            let upper = origin.withOffset(CGVector(dx: frame.midX, dy: frame.midY - frame.height * 0.26))
            for _ in 0..<5 where !sidebar.isHittable {
                lower.press(forDuration: 0.1, thenDragTo: upper, withVelocity: .slow, thenHoldForDuration: 0.3)
            }
        }
        XCTAssertTrue(sidebar.exists, app.debugDescription)
        XCTAssertTrue(sidebar.isHittable, app.debugDescription)

        // Quick actions remain searchable when filtering
        query.tap()
        app.typePinyinFixture(["检视器"], into: query)
        XCTAssertTrue(app.staticTexts["快捷操作"].waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertTrue(
            app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "会话检视器")).firstMatch.waitForExistence(timeout: 5),
            app.debugDescription
        )

        // Search friend persona
        app.tapAfterTyping(app.buttons["清除搜索"])
        app.typePinyinFixture(["林舟"], into: query)
        XCTAssertTrue(app.staticTexts["好友"].waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertTrue(app.staticTexts["林舟"].waitForExistence(timeout: 5), app.debugDescription)

        // Search settings shortcut and deep-link directly to WebDAV settings
        app.tapAfterTyping(app.buttons["清除搜索"])
        app.typeSettingsSearch("WebDAV", into: query)
        let webDAVJump = app.buttons["WebDAV 加密云同步"]
        XCTAssertTrue(webDAVJump.waitForExistence(timeout: 5), app.debugDescription)
        waitForSettledKeyboard(in: app, nextTo: webDAVJump)
        app.tapAfterTyping(webDAVJump)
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
        XCTAssertGreaterThanOrEqual(closePopover.frame.width, 44)
        XCTAssertGreaterThanOrEqual(closePopover.frame.height, 44)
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
