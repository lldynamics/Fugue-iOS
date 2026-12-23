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
            // SpringBoard exposes Cancel while the dialog is still animating.
            tapWhenSettled(systemCancel, in: system)
            XCTAssertTrue(systemCancel.waitForNonExistence(timeout: 5))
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

    func testModeMenuKeepsRequestOptionsAndRetiresRoundtable() {
        let app = XCUIApplication()
        app.launchArguments = ["-ui-test-workspaces", "-ui-test-personas", "-ui-test-model-details",
                               "-iosbox.pref.simpleDailyMode", "NO", "-iosbox.pref.moduleGroupChatEnabled", "YES", "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        app.launch()
        if UIDevice.current.userInterfaceIdiom == .phone { app.buttons["inbox.resume"].tap() }
        let options = app.buttons["请求选项"].firstMatch
        XCTAssertTrue(options.waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertFalse(app.buttons["单聊"].exists)
        XCTAssertFalse(app.buttons["圆桌群聊"].exists)
        XCTAssertFalse(app.buttons["多模型对比"].exists)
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
        tapWhenSettled(app.buttons["chatComposer.model"], in: app)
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
        tapWhenSettled(app.buttons["chatComposer.model"], in: app)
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

    func testQuickAndManualSetupEachHaveOneEditableCustomAndLocalAddress() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-ui-test-workspaces", "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        app.launch()
        app.openWorkspaceSettings()
        for entry in ["settings.connectModel", "手动添加服务商"] {
            app.buttons[entry].tap()
            // A whole-window swipe can pull the iPad sheet down without scrolling
            // its contents. Keep both ends of the gesture inside the setup form.
            let form = app.collectionViews.containing(NSPredicate(
                format: "identifier IN %@", ["providerSetup.service", "providerSetup.name", "providerSetup.endpoint", "quickSetup.apiKey"]
            )).firstMatch
            for name in ["自定义服务商", "Ollama / 局域网本地模型"] {
                let service = app.buttons["providerSetup.service"]
                XCTAssertTrue(service.waitForExistence(timeout: 6))
                service.tap()
                let choices = app.collectionViews["providerSetup.templates"]
                XCTAssertTrue(choices.waitForExistence(timeout: 6))
                let item = choices.buttons[name]
                for _ in 0..<6 where !item.isHittable { choices.swipeUp() }
                XCTAssertTrue(item.isHittable, app.debugDescription)
                item.tap()
                let fields = app.textFields.matching(identifier: "providerSetup.endpoint")
                let endpoint = fields.firstMatch
                XCTAssertTrue(endpoint.waitForExistence(timeout: 6), app.debugDescription)
                XCTAssertTrue(form.exists, app.debugDescription)
                XCTAssertEqual(fields.count, 1)
                XCTAssertTrue(endpoint.isEnabled && endpoint.isHittable)
                if name.contains("Ollama") { XCTAssertTrue((endpoint.value as? String)?.contains("11434") == true) }
                // At accessibility sizes even the rows identifying this Form
                // can all be offscreen between the endpoint and Advanced.
                let bounds = form.frame.intersection(app.frame)
                XCTAssertFalse(bounds.isEmpty)
                let origin = app.coordinate(withNormalizedOffset: .zero)
                func point(_ fraction: CGFloat) -> XCUICoordinate {
                    origin.withOffset(CGVector(dx: bounds.minX - app.frame.minX + bounds.width * 0.7,
                                               dy: bounds.minY - app.frame.minY + bounds.height * fraction))
                }
                let upper = point(0.28), lower = point(0.79)
                let advancedName = app.textFields["providerSetup.name"]
                for _ in 0..<10 where !advancedName.exists || !advancedName.isHittable {
                    lower.press(forDuration: 0.05, thenDragTo: upper)
                }
                XCTAssertTrue(advancedName.isHittable, app.debugDescription)
                // The form recycles the top row on a short iPad sheet. Check both
                // regions while each one is visible, then recheck the top address.
                XCTAssertFalse(app.textFields["providerSetup.advancedEndpoint"].exists, app.debugDescription)
                let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
                shot.name = "\(entry) \(name)"
                shot.lifetime = .keepAlways
                add(shot)
                for _ in 0..<10 {
                    if service.exists && service.isHittable && endpoint.exists && endpoint.isHittable { break }
                    upper.press(forDuration: 0.05, thenDragTo: lower)
                }
                XCTAssertTrue(service.wait(for: \.isHittable, toEqual: true, timeout: 5), app.debugDescription)
                XCTAssertTrue(endpoint.isEnabled && endpoint.isHittable, app.debugDescription)
                XCTAssertEqual(fields.count, 1, "展开高级设置后仍应只有一个接口地址")
            }
            if entry == "settings.connectModel" { app.navigationBars["连接模型"].buttons["关闭"].tap() }
        }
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

    private func tapWhenSettled(_ button: XCUIElement, in app: XCUIApplication) {
        wait(for: [app.settledPosition(of: button)], timeout: 8)
        button.tap()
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
        let clear = app.buttons["清除 API Key"]
        XCTAssertTrue(clear.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertTrue(clear.isHittable)
        XCTAssertGreaterThanOrEqual(clear.frame.width, 44)
        XCTAssertGreaterThanOrEqual(clear.frame.height, 44)
        key.typeText("\n")
    }

}
