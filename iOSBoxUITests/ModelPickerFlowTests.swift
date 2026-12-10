import Network
import XCTest

@MainActor
final class ModelPickerFlowTests: XCTestCase {
    func testChatGPTConnectionOpensSystemAuthenticationAndCanBeCancelled() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-ui-test-workspaces", "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        app.launch()
        app.openWorkspaceSettings()
        app.buttons["settings.connectModel"].tap()
        let connect = app.buttons["settings.connectChatGPT"]
        XCTAssertTrue(connect.waitForExistence(timeout: 5))
        connect.tap()

        let system = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let cancelLabel = NSPredicate(format: "label IN %@", ["Cancel", "取消"])
        let systemCancel = system.alerts.buttons.matching(cancelLabel).firstMatch
        if systemCancel.waitForExistence(timeout: 8) {
            systemCancel.tap()
        } else {
            // An installation that previously allowed sign-in can open the browser directly.
            let browser = XCUIApplication(bundleIdentifier: "com.apple.SafariViewService")
            let close = browser.buttons.matching(NSPredicate(format: "label IN %@", ["Cancel", "取消", "Close", "关闭", "Done", "完成"])).firstMatch
            XCTAssertTrue(close.waitForExistence(timeout: 8), app.debugDescription)
            close.tap()
        }
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND enabled == true"), object: connect)
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 5), .completed)
    }

    func testArenaSendReviewShowsModelsAndCancelPreservesDraft() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-ui-test-workspaces", "-ui-test-personas", "-ui-test-model-details", "-ui-test-review-memory",
                               "-iosbox.pref.monthlyBudgetLimit", "1", "-iosbox.pref.monthlyBudgetCurrency", "USD",
                               "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        app.launch()
        if UIDevice.current.userInterfaceIdiom == .phone { app.buttons["inbox.resume"].tap() }
        let mode = app.buttons["单聊"].firstMatch
        XCTAssertTrue(mode.waitForExistence(timeout: 8), app.debugDescription)
        mode.tap()
        app.buttons["多模型对比"].tap()
        let picker = app.navigationBars["选择并发对比模型"]
        XCTAssertTrue(picker.waitForExistence(timeout: 8), app.debugDescription)
        let twoModels = picker.buttons["开启对比 (2)"]
        for name in ["sample-a", "sample-b"] where !twoModels.exists {
            let row = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", name)).firstMatch
            for _ in 0..<3 where !row.isHittable { app.swipeUp() }
            XCTAssertTrue(row.isHittable, app.debugDescription)
            if !row.isSelected { row.tap() }
        }
        XCTAssertTrue(twoModels.exists, app.debugDescription)
        XCTAssertTrue(twoModels.isEnabled, app.debugDescription)
        twoModels.tap()

        let field = app.descendants(matching: .any).matching(identifier: "chatComposer.input").firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 8), app.debugDescription)
        let draft = field.value as? String
        XCTAssertFalse(draft?.isEmpty ?? true)
        app.buttons["发送"].tap()
        let review = app.navigationBars["发送前确认"]
        XCTAssertTrue(review.waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "约 2 次模型请求")).firstMatch.exists)
        let budget = app.staticTexts["sendReview.budget"]
        XCTAssertTrue(budget.waitForExistence(timeout: 4), app.debugDescription)
        let initialBudget = budget.label
        app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "个人记忆")).firstMatch.tap()
        let row = app.switches["走访笔记优先记录原话。"].firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 3), app.debugDescription)
        let toggle = row.switches.firstMatch.exists ? row.switches.firstMatch : row
        toggle.tap()
        XCTAssertNotEqual(budget.label, initialBudget)
        toggle.tap()
        XCTAssertEqual(budget.label, initialBudget)
        review.buttons["取消"].tap()
        XCTAssertEqual(field.value as? String, draft)
    }

    func testQuickSetupRequiresReverificationAfterEditingTheKey() throws {
        continueAfterFailure = false
        let ready = expectation(description: "Loopback fixture ready")
        let initialProbe = expectation(description: "Initial connection verified")
        let editedKeyProbe = expectation(description: "New API key verified before saving")
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: params)
        let queue = DispatchQueue(label: "quick-setup-fixture")
        listener.stateUpdateHandler = { if case .ready = $0 { ready.fulfill() } }
        listener.newConnectionHandler = { connection in
            connection.start(queue: queue)
            connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { data, _, _, _ in
                let request = String(decoding: data ?? Data(), as: UTF8.self)
                let body: String, type: String
                if request.hasPrefix("GET /v1/models ") {
                    type = "application/json"
                    body = #"{"data":[{"id":"fixture-chat"}]}"#
                } else {
                    XCTAssertTrue(request.hasPrefix("POST /v1/chat/completions "))
                    if request.lowercased().contains("authorization: bearer changed-key\r\n") {
                        editedKeyProbe.fulfill()
                    } else {
                        XCTAssertFalse(request.lowercased().contains("authorization:"))
                        initialProbe.fulfill()
                    }
                    type = "text/event-stream"
                    body = "data: {\"choices\":[{\"delta\":{\"content\":\"pong\"}}]}\n\ndata: [DONE]\n\n"
                }
                let response = "HTTP/1.1 200 OK\r\nContent-Type: \(type)\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n" + body
                connection.send(content: Data(response.utf8), completion: .contentProcessed { _ in connection.cancel() })
            }
        }
        listener.start(queue: queue)
        defer { listener.cancel() }
        wait(for: [ready], timeout: 10)

        let app = XCUIApplication()
        app.launchArguments = ["-ui-test-model-picker", "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        app.launch()
        if UIDevice.current.userInterfaceIdiom == .phone { app.buttons["inbox.newQuestion"].tap() }
        app.buttons["chatComposer.model"].tap()
        app.buttons["导入连接信息"].tap()
        let config = app.secureTextFields["quickSetup.configInput"]
        let form = app.collectionViews["quickSetup.form"]
        for _ in 0..<4 where !config.isHittable { form.swipeUp() }
        XCTAssertTrue(config.isHittable, app.debugDescription)
        config.tap()
        let localURL = "http://127.0.0.1:\(try XCTUnwrap(listener.port).rawValue)/v1"
        config.typeText(localURL)
        let maskedInput = try XCTUnwrap(config.value as? String)
        XCTAssertFalse(maskedInput.isEmpty)
        XCTAssertFalse(maskedInput.contains(localURL))
        let recognize = app.buttons["quickSetup.recognizeImport"]
        if UIDevice.current.userInterfaceIdiom == .phone {
            XCTAssertTrue(app.navigationBars["连接模型"].buttons["quickSetup.recognizeImport"].exists, app.debugDescription)
        }
        waitForSettledKeyboard(in: app, nextTo: recognize)
        recognize.tap()
        XCTAssertTrue(config.waitForNonExistence(timeout: 5), app.debugDescription)
        let verify = app.buttons["quickSetup.verify"]
        for _ in 0..<5 where !verify.isHittable { form.swipeDown() }
        XCTAssertTrue(verify.isHittable, app.debugDescription)
        verify.tap()
        wait(for: [initialProbe], timeout: 10)
        let done = app.buttons["quickSetup.finish"]
        XCTAssertTrue(done.waitForExistence(timeout: 10), app.debugDescription)

        let key = app.secureTextFields["quickSetup.apiKey"]
        for _ in 0..<5 where !key.isHittable { form.swipeDown() }
        XCTAssertTrue(key.isHittable, app.debugDescription)
        enterSetupKey("changed-key", in: app)
        XCTAssertTrue(verify.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertFalse(done.exists)
        for _ in 0..<4 where !verify.isHittable { form.swipeUp() }
        XCTAssertTrue(verify.isHittable, app.debugDescription)
        verify.tap()
        wait(for: [editedKeyProbe], timeout: 10)
        XCTAssertTrue(done.waitForExistence(timeout: 10), app.debugDescription)
        done.tap()
        let selected = app.buttons.matching(NSPredicate(format: "identifier == %@ AND label CONTAINS %@",
                                                        "chatComposer.model", "fixture-chat")).firstMatch
        XCTAssertTrue(selected.waitForExistence(timeout: 10), app.debugDescription)
    }

    func testEmptyPickerCanCancelOrVerifyAndReturnToTheSameDraft() throws {
        continueAfterFailure = false
        let ready = expectation(description: "Loopback fixture ready")
        let probe = expectation(description: "Fixed verification request received")
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: params)
        let queue = DispatchQueue(label: "model-picker-fixture")
        listener.stateUpdateHandler = { if case .ready = $0 { ready.fulfill() } }
        listener.newConnectionHandler = { connection in
            connection.start(queue: queue)
            connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { data, _, _, _ in
                let request = String(decoding: data ?? Data(), as: UTF8.self)
                let body: String, type: String
                if request.hasPrefix("GET /v1/models ") {
                    type = "application/json"
                    body = #"{"data":[{"id":"fixture-chat"}]}"#
                } else {
                    XCTAssertTrue(request.hasPrefix("POST /v1/chat/completions "))
                    XCTAssertFalse(request.contains("keep this draft"))
                    type = "text/event-stream"
                    body = "data: {\"choices\":[{\"delta\":{\"content\":\"pong\"}}]}\n\ndata: [DONE]\n\n"
                    probe.fulfill()
                }
                let response = "HTTP/1.1 200 OK\r\nContent-Type: \(type)\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n" + body
                connection.send(content: Data(response.utf8), completion: .contentProcessed { _ in connection.cancel() })
            }
        }
        listener.start(queue: queue)
        defer { listener.cancel() }
        wait(for: [ready], timeout: 10)
        let app = XCUIApplication()
        app.launchArguments = ["-ui-test-model-picker", "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        app.launchEnvironment["UI_TEST_MODEL_PORT"] = String(try XCTUnwrap(listener.port).rawValue)
        app.launch()
        if UIDevice.current.userInterfaceIdiom == .phone { app.buttons["inbox.newQuestion"].tap() }
        let field = app.descendants(matching: .any).matching(identifier: "chatComposer.input").firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 8))
        field.tap()
        field.typeText("keep this draft")
        let connect = app.buttons["chatComposer.model"]
        XCTAssertTrue(connect.isHittable, "The model button must be reachable while editing the first draft")
        connect.tap()
        let setup = app.navigationBars["连接模型"]
        XCTAssertTrue(setup.waitForExistence(timeout: 8), app.debugDescription)
        setup.buttons["取消"].tap()
        XCTAssertTrue(connect.waitForExistence(timeout: 8))
        XCTAssertEqual(field.value as? String, "keep this draft")
        connect.tap()
        let manual = app.buttons["quickSetup.savedProviders"]
        for _ in 0..<4 where !manual.isHittable { app.swipeUp() }
        manual.tap()
        app.buttons["Local Fixture"].tap()
        let enable = app.switches["provider.enabled"]
        XCTAssertTrue(enable.waitForExistence(timeout: 8))
        let key = app.textFields["provider.setup.key"].firstMatch
        let secureKey = app.secureTextFields["provider.setup.key"].firstMatch
        XCTAssertTrue(key.exists || secureKey.exists)
        let enableControl = enable.switches.firstMatch
        XCTAssertTrue(enableControl.exists)
        enableControl.tap()
        let verify = app.buttons["provider.setup.verify"]
        XCTAssertTrue(verify.isEnabled, "Verification should be available after enabling the local provider.\n\(app.debugDescription)")
        let advanced = app.buttons["provider.setup.advanced"]
        XCTAssertTrue(advanced.waitForExistence(timeout: 5))
        advanced.tap()
        let address = app.textFields.matching(NSPredicate(format: "value CONTAINS %@", "127.0.0.1")).firstMatch
        XCTAssertTrue(address.waitForExistence(timeout: 5), app.debugDescription)
        app.navigationBars["Local Fixture"].buttons.firstMatch.tap()
        for _ in 0..<7 where !verify.isHittable { app.swipeUp() }
        XCTAssertTrue(verify.isEnabled, app.debugDescription)
        verify.tap()
        wait(for: [probe], timeout: 10)
        let selected = app.buttons.matching(NSPredicate(format: "identifier == %@ AND label CONTAINS %@", "chatComposer.model", "fixture-chat")).firstMatch
        XCTAssertTrue(selected.waitForExistence(timeout: 10), app.debugDescription)
        XCTAssertFalse(app.staticTexts["chatComposer.connectionHint"].exists)
        XCTAssertEqual(field.value as? String, "keep this draft")
    }

    func testConfiguredChatCanConnectAnotherProviderAndCorrectItsIssuer() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-ui-test-workspaces", "-ui-test-personas",
                               "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        app.launch()
        if UIDevice.current.userInterfaceIdiom == .phone { app.buttons["inbox.resume"].tap() }
        app.buttons["chatComposer.model"].tap()
        app.buttons["modelPicker.configure"].tap()

        let service = app.buttons["providerSetup.service"]
        XCTAssertTrue(service.waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["api.openai.com · Responses API"].exists)
        service.tap()
        XCTAssertFalse(app.buttons["OpenAI Responses API"].exists)
        selectDeepSeek(in: app)
        XCTAssertTrue(app.staticTexts["api.deepseek.com · Chat Completions"].exists)

        enterSetupKey("sk-proj-fixture", in: app)
        XCTAssertFalse(app.buttons["quickSetup.verify"].isEnabled, app.debugDescription)
        let correction = app.buttons["providerSetup.correctIssuer"]
        XCTAssertTrue(correction.isHittable, app.debugDescription)
        correction.tap()
        XCTAssertTrue(app.staticTexts["api.openai.com · Responses API"].waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertTrue(app.buttons["quickSetup.verify"].isEnabled)
        XCTAssertFalse(app.buttons["quickSetup.finish"].exists)
        app.navigationBars["连接模型"].buttons["取消"].tap()
        XCTAssertTrue(app.navigationBars["切换对话模型"].waitForExistence(timeout: 5))
    }

    func testSettingsCanCorrectAKeyInAnExistingProviderWithoutSavingItThere() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-ui-test-workspaces", "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        app.launch()
        app.openWorkspaceSettings()
        app.buttons["settings.connectModel"].tap()
        XCTAssertTrue(app.staticTexts["api.openai.com · Responses API"].waitForExistence(timeout: 5))
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "ConnectModel"
        screenshot.lifetime = .keepAlways
        add(screenshot)
        app.navigationBars["连接模型"].buttons["关闭"].tap()

        app.buttons["手动添加服务商"].tap()
        app.buttons["providerSetup.service"].tap()
        selectDeepSeek(in: app)
        app.buttons["创建"].tap()
        XCTAssertTrue(app.navigationBars["DeepSeek 深度求索"].waitForExistence(timeout: 5))
        let key = app.secureTextFields["provider.setup.key"]
        for _ in 0..<5 where !key.isHittable { app.swipeUp() }
        let original = key.value as? String
        key.tap()
        key.typeText("sk-proj-fixture\n")
        let fix = app.buttons["providerSetup.correctIssuer"]
        XCTAssertTrue(fix.waitForExistence(timeout: 5), app.debugDescription)
        fix.tap()
        XCTAssertTrue(app.staticTexts["api.openai.com · Responses API"].waitForExistence(timeout: 5), app.debugDescription)
        app.navigationBars["连接模型"].buttons["关闭"].tap()
        XCTAssertTrue(app.navigationBars["DeepSeek 深度求索"].waitForExistence(timeout: 5))
        XCTAssertEqual(key.value as? String, original)
    }

    private func selectDeepSeek(in app: XCUIApplication) {
        let templates = app.collectionViews["providerSetup.templates"]
        XCTAssertTrue(templates.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertFalse(templates.staticTexts["聚合与高速推理"].exists)
        XCTAssertFalse(templates.buttons["OpenRouter"].exists)
        let deepSeek = templates.buttons["DeepSeek 深度求索"]
        for _ in 0..<5 where !deepSeek.isHittable { templates.swipeUp() }
        XCTAssertTrue(deepSeek.isHittable, app.debugDescription)
        deepSeek.tap()
    }

    private func enterSetupKey(_ value: String, in app: XCUIApplication) {
        let key = app.secureTextFields["quickSetup.apiKey"]
        key.tap()
        waitForSettledKeyboard(in: app, nextTo: key)
        key.typeText(value)
        XCTAssertTrue(app.buttons["清除 API Key"].waitForExistence(timeout: 5), app.debugDescription)
        key.typeText("\n")
    }

    private func waitForSettledKeyboard(in app: XCUIApplication, nextTo element: XCUIElement) {
        let keyboard = app.keyboards.firstMatch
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
