import XCTest

@MainActor
final class PadVisualWalkthroughTests: XCTestCase {
    private let app = XCUIApplication()

    override func setUp() async throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .pad)
        continueAfterFailure = true
    }

    private func snap(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private func openSidebarChat(_ prefix: String) {
        app.openWorkspaceDrawerIfNeeded()
        let history = app.collectionViews["chat.history.list"]
        let row = history.buttons.matching(NSPredicate(format: "label BEGINSWITH %@ OR label CONTAINS %@", prefix, prefix)).firstMatch
        for _ in 0..<4 where !row.isHittable { history.swipeUp() }
        XCTAssertTrue(row.wait(for: \.isHittable, toEqual: true, timeout: 5), app.debugDescription)
        row.tap()
    }

    private func snapshotAndCloseSVGPreview() async {
        try? await Task.sleep(for: .milliseconds(2500))
        // The sidebar can leave too little space to dock even in landscape.
        // Close the presentation actually shown before navigating to another chat.
        let dockedClose = app.buttons["artifact.docked.close"]
        let sheet = app.navigationBars["SVG"]
        let docked = dockedClose.exists
        let close = docked ? dockedClose : sheet.buttons["关闭"]
        XCTAssertTrue(close.wait(for: \.isHittable, toEqual: true, timeout: 6), app.debugDescription)
        // A visible toolbar can sit above an empty web view. Check the loaded
        // 560 × 300 diagram from the walkthrough fixture in either presentation.
        // WebKit exposes the image's alt text as Other on some iOS versions.
        let diagram = app.webViews.descendants(matching: .any)
            .matching(NSPredicate(format: "label == %@", "SVG Preview")).firstMatch
        let loaded = diagram.waitForExistence(timeout: 6)
        snap(docked ? "04_docked_artifact_canvas_split" : "04_svg_preview_sheet")
        XCTAssertTrue(loaded, "The SVG image must load inside the preview")
        if loaded {
            let frame = diagram.frame
            XCTAssertGreaterThan(frame.width, 100)
            XCTAssertEqual(frame.height, frame.width * 300 / 560, accuracy: 2)
            XCTAssertTrue(app.frame.contains(frame))
        }
        if docked {
            let collapsible = app.buttons["artifact.source.collapsed"].firstMatch
            XCTAssertTrue(collapsible.exists)
            if collapsible.isHittable {
                collapsible.tap()
                XCTAssertTrue(app.buttons["artifact.source.expanded"].firstMatch.exists)
            }
        } else {
            XCTAssertTrue(sheet.buttons["预览"].isSelected)
            XCTAssertTrue(sheet.buttons["源码"].isHittable)
        }
        close.tap()
        XCTAssertTrue(close.waitForNonExistence(timeout: 6))
    }

    func testCaptureAllPadScreensForVisualAudit() async throws {
        let originalOrientation = XCUIDevice.shared.orientation
        addTeardownBlock { @MainActor in XCUIDevice.shared.orientation = originalOrientation }
        XCUIDevice.shared.orientation = .landscapeLeft

        app.launchArguments = [
            "-ui-test-workspaces",
            "-ui-test-personas",
            "-ui-test-source-layout",
            "-ui-test-model-details",
            "-ui-test-visual-walkthrough",
            "-iosbox.pref.simpleDailyMode", "NO",
            "-AppleLanguages", "(zh-Hans)",
            "-AppleLocale", "zh_CN"
        ]
        app.launch()

        // 1. Landing Writing Workspace + Default Expanded Sidebar
        _ = app.descendants(matching: .any).matching(identifier: "chatComposer.input").firstMatch.waitForExistence(timeout: 8)
        try? await Task.sleep(for: .milliseconds(600))
        snap("01_landing_workspace_landscape")
        let widePad = app.windows.firstMatch.frame.width >= 1180
        if widePad {
            XCTAssertTrue(app.navigationBars["继续草稿"].waitForExistence(timeout: 5))
            XCTAssertEqual(app.buttons.matching(NSPredicate(format: "label == %@", "选择模型")).count, 1)
            XCTAssertTrue(app.buttons["study.home"].isHittable)
            let chatTab = app.buttons["pad.space.chat"]
            let shelfTab = app.buttons["pad.space.bookshelf"]
            XCTAssertTrue(chatTab.isHittable && shelfTab.isHittable)
            XCTAssertEqual(chatTab.frame.midY, shelfTab.frame.midY, accuracy: 2)
        }

        // 2. Command Palette (⌘K) with Active Highlight & Shortcut Hints
        let cmdBtn = app.buttons["workspace.commandPalette"]
        if cmdBtn.waitForExistence(timeout: 4) {
            cmdBtn.tap()
            _ = app.textFields["commandPalette.search"].waitForExistence(timeout: 4)
            try? await Task.sleep(for: .milliseconds(500))
            snap("02_command_palette_landscape")
            if app.buttons["关闭"].firstMatch.isHittable {
                app.buttons["关闭"].firstMatch.tap()
            }
            try? await Task.sleep(for: .milliseconds(400))
        }

        // 3. SVG Artifact + Docked Right-Side Split Canvas + Reply Action Bar
        openSidebarChat("系统架构图与插画")
        try? await Task.sleep(for: .milliseconds(600))
        snap("03a_chat_reply_actions_and_paste_drawer_closed")

        let plusBtn = app.buttons["添加附件与能力"]
        if plusBtn.isHittable {
            plusBtn.tap()
            try? await Task.sleep(for: .milliseconds(450))
            snap("03b_composer_capability_drawer_with_paste_image")
            let closeDrawer = app.buttons["收起工具面板"]
            if closeDrawer.isHittable { closeDrawer.tap() }
            try? await Task.sleep(for: .milliseconds(350))
        }

        let previewBtn = app.buttons.matching(NSPredicate(format: "label == %@", "预览")).firstMatch
        XCTAssertTrue(previewBtn.waitForExistence(timeout: 4))
        previewBtn.tap()
        await snapshotAndCloseSVGPreview()

        XCTAssertFalse(app.buttons["attachment.editRegion"].exists)

        openSidebarChat("四模型架构推演对比")
        snap("06_saved_answers")

        // 6. Dual-Column Reading Split + Typography Popover + Searchable Chapter Popover
        openSidebarChat("远山夜航志")
        try? await Task.sleep(for: .milliseconds(700))
        snap("07a_reading_triple_pane_13inch")

        let typoBtn = app.buttons["reading.typography"]
        if typoBtn.waitForExistence(timeout: 4), typoBtn.isHittable {
            typoBtn.tap()
            try? await Task.sleep(for: .milliseconds(500))
            snap("07b_reading_typography_popover")
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.05)).tap()
            try? await Task.sleep(for: .milliseconds(350))
        }

        let chapBtn = app.buttons["reading.chapters"]
        if chapBtn.waitForExistence(timeout: 4), chapBtn.isHittable {
            chapBtn.tap()
            try? await Task.sleep(for: .milliseconds(500))
            snap("07c_reading_searchable_chapters_popover")
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.05)).tap()
            try? await Task.sleep(for: .milliseconds(350))
        }

        // 7. Full-Stage iPad Bookshelf
        app.expandPadWorkspacesIfNeeded()
        if app.buttons["pad.space.bookshelf"].waitForExistence(timeout: 4) {
            app.buttons["pad.space.bookshelf"].tap()
            try? await Task.sleep(for: .milliseconds(600))
            snap("08_bookshelf_landscape")
        }

        if widePad {
            app.openWorkspaceLibrary()
            XCTAssertTrue(app.buttons["library.saved.open"].waitForExistence(timeout: 5))
            XCTAssertTrue(app.buttons["library.tile.notes"].exists)
            XCTAssertTrue(app.buttons["library.tile.bookmarks"].exists)
            XCTAssertFalse(app.buttons["workspace.workshop.books"].exists)
            XCTAssertFalse(app.staticTexts["最近在读"].exists)
            XCTAssertFalse(app.staticTexts["我的书架"].exists)
            XCTAssertFalse(app.buttons["workspace.usage"].exists)
            snap("08b_library_without_duplicate_bookshelf")
        }

        // 8. Friends Workspace
        app.expandPadWorkspacesIfNeeded()
        if app.buttons["pad.space.friends"].waitForExistence(timeout: 4) {
            app.buttons["pad.space.friends"].tap()
            try? await Task.sleep(for: .milliseconds(600))
            snap("09_friends_dual_column_landscape")
            if widePad {
                XCTAssertTrue(app.buttons["pad.space.chat"].isHittable)
                XCTAssertTrue(app.buttons["pad.space.bookshelf"].isHittable)
            }
        }

        // 9. Friends activities on iPad.
        XCTAssertFalse(app.buttons["friends.roundtables"].exists)
        app.selectWorkshopSection("学习")
        try? await Task.sleep(for: .milliseconds(700))
        snap("11_english_coach_two_column_study_desk")
        if widePad {
            XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "coach.today.twoColumnDesk").firstMatch
                .waitForExistence(timeout: 5), "The tutor should use the dual-column study desk on a 13-inch iPad")
        }

        app.navigationBars.buttons["完成"].firstMatch.tap()

        // 10. Usage & Speed Ledger 4-Column KPI Row + Dual-Column Leaderboard
        let dock = app.descendants(matching: .any).matching(identifier: "workspace.bottomDock").firstMatch
        if dock.buttons["用量"].waitForExistence(timeout: 4) {
            dock.buttons["用量"].tap()
            try? await Task.sleep(for: .milliseconds(700))
            snap("12_usage_ledger_four_kpi_and_charts")
        }

        // 11. Settings Split View
        if dock.buttons["设置"].waitForExistence(timeout: 4) {
            dock.buttons["设置"].tap()
            try? await Task.sleep(for: .milliseconds(600))
            snap("13_settings_dual_column_overview")
        }

        // 12. Portrait Adaptive Orientation Check
        openSidebarChat("系统架构图与插画")
        XCUIDevice.shared.orientation = .portrait
        try? await Task.sleep(for: .milliseconds(900))
        snap("14_portrait_chat_adaptive")

        // 13. Dark Night-Ink Mode Check
        app.terminate()
        XCUIDevice.shared.orientation = .landscapeLeft
        app.launchArguments.append("-ui-test-dark-appearance")
        app.launch()
        try? await Task.sleep(for: .milliseconds(700))
        openSidebarChat("四模型架构推演对比")
        try? await Task.sleep(for: .milliseconds(700))
        snap("15_dark_night_ink_saved_answers")
    }

    func testDockedCanvasSnapshotOnly() async throws {
        let originalOrientation = XCUIDevice.shared.orientation
        addTeardownBlock { @MainActor in XCUIDevice.shared.orientation = originalOrientation }
        XCUIDevice.shared.orientation = .landscapeLeft

        app.launchArguments = [
            "-ui-test-workspaces",
            "-ui-test-personas",
            "-ui-test-source-layout",
            "-ui-test-model-details",
            "-ui-test-visual-walkthrough",
            "-iosbox.pref.simpleDailyMode", "NO",
            "-AppleLanguages", "(zh-Hans)",
            "-AppleLocale", "zh_CN"
        ]
        app.launch()
        openSidebarChat("系统架构图与插画")
        let previewBtn = app.buttons.matching(NSPredicate(format: "label == %@", "预览")).firstMatch
        XCTAssertTrue(previewBtn.waitForExistence(timeout: 5))
        previewBtn.tap()
        await snapshotAndCloseSVGPreview()
    }
}
