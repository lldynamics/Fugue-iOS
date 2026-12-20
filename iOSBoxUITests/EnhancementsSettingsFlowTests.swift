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

    func testPhoneSettingsSearchFiltersAndOpensWebDAV() throws {
        let app = try launchSettings()
        let search = app.searchFields["搜索设置或服务商"]
        XCTAssertTrue(search.waitForExistence(timeout: 5))
        search.tap()
        search.typeText("WebDAV")

        let storage = app.buttons["settings.webDAV"]
        XCTAssertTrue(storage.waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["settings.mcpServers"].exists)
        storage.tap()
        XCTAssertTrue(app.navigationBars["WebDAV 加密云同步"].waitForExistence(timeout: 5), app.debugDescription)
    }

    func testMCPPresetsSettingsFlow() throws {
        let app = try launchSettings()

        // Remote MCP server presets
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
        // SwiftUI exposes the selected name in the combined label on recent iOS versions.
        func selectedEngine() -> String? {
            let label = enginePicker.label
            let value = enginePicker.value as? String
            return ["Tavily", "Exa", "Brave Search", "SearXNG"].first { label.contains($0) || value == $0 }
        }
        let originalEngine = try XCTUnwrap(selectedEngine())
        let address = app.textFields["search.searxngURL"]
        func selectEngine(_ name: String) {
            enginePicker.tap()
            let option = app.buttons[name].firstMatch
            XCTAssertTrue(option.waitForExistence(timeout: 3), app.debugDescription)
            option.tap()
            XCTAssertEqual(selectedEngine(), name)
        }
        // A previous launch may already have selected SearXNG. Exercise an actual change in either case.
        if originalEngine == "SearXNG" { selectEngine("Tavily") }
        XCTAssertTrue(address.waitForNonExistence(timeout: 4))
        selectEngine("SearXNG")
        XCTAssertTrue(address.waitForExistence(timeout: 4), app.debugDescription)
        if originalEngine != "SearXNG" {
            selectEngine(originalEngine)
            XCTAssertTrue(address.waitForNonExistence(timeout: 4))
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
        let initiallyEnabled = try XCTUnwrap(toggle.value as? String) == "1"
        if !initiallyEnabled { toggle.tap() }
        let modelField = app.textFields["Embedding 模型 ID"]
        for _ in 0..<3 where !modelField.exists { app.swipeUp() }
        XCTAssertTrue(modelField.waitForExistence(timeout: 4), app.debugDescription)
        if !initiallyEnabled {
            for _ in 0..<3 where !toggle.isHittable { app.swipeDown() }
            toggle.tap()
            XCTAssertTrue(modelField.waitForNonExistence(timeout: 4))
            XCTAssertEqual(toggle.value as? String, "0")
        }
    }
}
