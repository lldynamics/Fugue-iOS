import XCTest

@MainActor
final class PadVisualWalkthroughTests: XCTestCase {
    private let app = XCUIApplication()

    override func setUpWithError() throws {
        try super.setUpWithError()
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
        if row.waitForExistence(timeout: 5) {
            row.tap()
        }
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
        openSidebarChat("系统架构图与插画改图")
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
        if previewBtn.waitForExistence(timeout: 4) {
            previewBtn.tap()
            try? await Task.sleep(for: .milliseconds(2500))
            snap("04_docked_artifact_canvas_split")
            let closeCanvas = app.buttons["artifact.docked.close"]
            if closeCanvas.exists { closeCanvas.tap() }
            try? await Task.sleep(for: .milliseconds(350))
        }

        // 4. Region Image Editor 2-Column Studio
        let regionBtn = app.buttons["选区改图"].firstMatch
        if regionBtn.waitForExistence(timeout: 4) {
            regionBtn.tap()
            let canvas = app.descendants(matching: .any).matching(identifier: "regionEditor.canvas").firstMatch
            _ = canvas.waitForExistence(timeout: 5)
            if canvas.isHittable {
                let start = canvas.coordinate(withNormalizedOffset: CGVector(dx: 0.56, dy: 0.14))
                let end = canvas.coordinate(withNormalizedOffset: CGVector(dx: 0.86, dy: 0.46))
                start.press(forDuration: 0.05, thenDragTo: end)
            }
            try? await Task.sleep(for: .milliseconds(500))
            snap("05_region_image_studio_two_column")
            // Swipe down or tap outside sheet to dismiss
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.03, dy: 0.5)).tap()
            try? await Task.sleep(for: .milliseconds(500))
        }

        // 5. 4-Column Arena Side-by-Side + Synchronized Reasoning Toggle
        openSidebarChat("四模型架构推演对比")
        try? await Task.sleep(for: .milliseconds(700))
        snap("06a_arena_four_columns_collapsed_thinking")
        let expandAllThinking = app.buttons["展开全部思考"].firstMatch
        if expandAllThinking.waitForExistence(timeout: 3), expandAllThinking.isHittable {
            expandAllThinking.tap()
            try? await Task.sleep(for: .milliseconds(500))
            snap("06b_arena_four_columns_expanded_thinking")
        }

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

        // 8. Dual-Column Friends & Roundtables Workspace
        app.expandPadWorkspacesIfNeeded()
        if app.buttons["pad.space.friends"].waitForExistence(timeout: 4) {
            app.buttons["pad.space.friends"].tap()
            try? await Task.sleep(for: .milliseconds(600))
            snap("09_friends_dual_column_landscape")
        }

        // 9. Workshop Multi-Column Presets Grid + Roundtables Grid + 2-Column English Coach Desk
        app.openWorkspaceLibrary()
        try? await Task.sleep(for: .milliseconds(600))
        snap("10a_workshop_presets_multicolumn_grid")

        if app.buttons["圆桌"].isHittable {
            app.buttons["圆桌"].tap()
            try? await Task.sleep(for: .milliseconds(500))
            snap("10b_workshop_roundtables_multicolumn_grid")
        }

        app.selectWorkshopSection("学习")
        try? await Task.sleep(for: .milliseconds(700))
        snap("11_english_coach_two_column_study_desk")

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
        openSidebarChat("系统架构图与插画改图")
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
        snap("15_dark_night_ink_four_column_arena")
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
        openSidebarChat("系统架构图与插画改图")
        let previewBtn = app.buttons.matching(NSPredicate(format: "label == %@", "预览")).firstMatch
        XCTAssertTrue(previewBtn.waitForExistence(timeout: 5))
        previewBtn.tap()
        try? await Task.sleep(for: .milliseconds(2500))
        snap("04_docked_artifact_canvas_split")
    }
}
