import XCTest

@MainActor
final class EnhancementsSettingsFlowTests: XCTestCase {
    private func launchSettings() throws -> XCUIApplication {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .phone)
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = [
            "-ui-test-workspaces",
            "-ui-test-model-details",
            "-AppleLanguages", "(zh-Hans)",
            "-AppleLocale", "zh_CN"
        ]
        app.launch()
        app.openWorkspaceSettings()
        return app
    }

    private func scrollToAndTap(_ element: XCUIElement, in app: XCUIApplication, maxSwipes: Int = 8, file: StaticString = #filePath, line: UInt = #line) {
        for _ in 0..<maxSwipes where !element.isHittable {
            app.swipeUp()
        }
        XCTAssertTrue(element.waitForExistence(timeout: 4) && element.isHittable, app.debugDescription, file: file, line: line)
        element.tap()
    }

    func testPhoneSettingsSearchFiltersAndOpensS3Sync() throws {
        let app = try launchSettings()
        let search = app.searchFields["搜索设置或服务商"]
        XCTAssertTrue(search.waitForExistence(timeout: 5))
        search.tap()
        search.typeText("R2")

        let storage = app.buttons["settings.s3Sync"]
        XCTAssertTrue(storage.waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["settings.mcpServers"].exists)
        storage.tap()
        XCTAssertTrue(app.textFields["s3Sync.endpoint"].waitForExistence(timeout: 5), app.debugDescription)
    }

    func testMCPPresetsAndS3AutoSyncSettingsFlow() throws {
        let app = try launchSettings()

        // 1. Remote MCP Server presets & custom headers editor
        let mcpRow = app.buttons["settings.mcpServers"]
        scrollToAndTap(mcpRow, in: app)
        XCTAssertTrue(app.navigationBars["MCP 外部工具服务"].waitForExistence(timeout: 5), app.debugDescription)

        let addServer = app.buttons["mcp.addServer"]
        scrollToAndTap(addServer, in: app)
        XCTAssertTrue(app.navigationBars["添加 MCP 服务"].waitForExistence(timeout: 5), app.debugDescription)

        let context7 = app.buttons["mcp.preset.context7"]
        XCTAssertTrue(context7.waitForExistence(timeout: 4), app.debugDescription)
        context7.tap()

        let endpointField = app.textFields["mcp.editor.endpoint"]
        XCTAssertEqual(endpointField.value as? String, "https://mcp.context7.com/mcp")

        app.buttons["mcp.editor.cancel"].tap()
        XCTAssertTrue(app.navigationBars["MCP 外部工具服务"].waitForExistence(timeout: 5))
        app.navigationBars.buttons.element(boundBy: 0).tap()
        XCTAssertTrue(app.navigationBars["服务商与设置"].waitForExistence(timeout: 5))

        // 2. S3 / R2 Encrypted Sync presets & auto-sync controls
        let s3Row = app.buttons["settings.s3Sync"]
        scrollToAndTap(s3Row, in: app)
        XCTAssertTrue(app.navigationBars["S3 / R2 加密对象存储同步"].waitForExistence(timeout: 5), app.debugDescription)

        let r2Button = app.buttons["Cloudflare R2"]
        XCTAssertTrue(r2Button.waitForExistence(timeout: 4), app.debugDescription)
        r2Button.tap()

        let s3Endpoint = app.textFields["s3Sync.endpoint"]
        let s3Region = app.textFields["s3Sync.region"]
        XCTAssertEqual(s3Endpoint.value as? String, "https://<account-id>.r2.cloudflarestorage.com")
        XCTAssertEqual(s3Region.value as? String, "auto")

        let autoSyncToggle = app.switches["s3Sync.autoSyncToggle"]
        for _ in 0..<4 where !autoSyncToggle.exists { app.swipeUp() }
        XCTAssertTrue(autoSyncToggle.exists, app.debugDescription)

        let incremental = app.buttons["sync.incrementalPush"]
        for _ in 0..<6 where !incremental.exists { app.swipeUp() }
        XCTAssertTrue(incremental.exists, app.debugDescription)
        XCTAssertTrue(incremental.label.contains("本次增量推送"))
        XCTAssertFalse(incremental.isEnabled, "Choosing a storage preset alone must not enable upload.")
    }

    func testMultiSearchKnowledgeEmbeddingAndOnDeviceUtilitySettingsFlow() throws {
        let app = try launchSettings()

        // 1. On-Device FoundationModels toggle in New Chat Defaults
        let defaultsRow = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "新对话默认设置")).firstMatch
        scrollToAndTap(defaultsRow, in: app)
        XCTAssertTrue(app.navigationBars["新对话默认设置"].waitForExistence(timeout: 5), app.debugDescription)
        let onDeviceSwitch = app.switches["newChat.preferOnDeviceUtility"]
        for _ in 0..<4 where !onDeviceSwitch.exists { app.swipeUp() }
        XCTAssertTrue(onDeviceSwitch.exists, app.debugDescription)
        app.navigationBars.buttons.element(boundBy: 0).tap()
        XCTAssertTrue(app.navigationBars["服务商与设置"].waitForExistence(timeout: 5))

        // 2. Multi-Search Engine Picker (switching to SearXNG reveals custom instance URL)
        let searchRow = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "联网搜索")).firstMatch
        scrollToAndTap(searchRow, in: app)
        XCTAssertTrue(app.navigationBars["联网搜索"].waitForExistence(timeout: 5), app.debugDescription)
        let enginePicker = app.buttons["search.enginePicker"]
        XCTAssertTrue(enginePicker.waitForExistence(timeout: 4), app.debugDescription)
        enginePicker.tap()
        let searxngOption = app.buttons["SearXNG"].firstMatch
        if searxngOption.waitForExistence(timeout: 3) {
            searxngOption.tap()
            XCTAssertTrue(app.textFields["search.searxngURL"].waitForExistence(timeout: 4), app.debugDescription)
        }
        app.navigationBars.buttons.element(boundBy: 0).tap()
        XCTAssertTrue(app.navigationBars["服务商与设置"].waitForExistence(timeout: 5))

        // 3. BYOK Embedding toggle in Knowledge Search Settings
        let knowledgeRow = app.buttons["settings.knowledgeSearch"]
        scrollToAndTap(knowledgeRow, in: app)
        let byokRow = app.switches["knowledge.byokEmbeddingToggle"]
        for _ in 0..<4 where !byokRow.isHittable { app.swipeUp() }
        XCTAssertTrue(byokRow.exists, app.debugDescription)
        let nested = byokRow.switches.firstMatch
        let toggle = nested.exists ? nested : byokRow
        if (toggle.value as? String) == "0" {
            toggle.tap()
        }
        let modelField = app.textFields["Embedding 模型 ID"]
        for _ in 0..<3 where !modelField.exists { app.swipeUp() }
        XCTAssertTrue(modelField.waitForExistence(timeout: 4), app.debugDescription)
    }
}
