import XCTest

// The simulator can leave XCTest waiting for an animation that only ends after
// the next touch. Keep the built-in gestures unless the managed host is present.
@MainActor
extension XCUIApplication {
    func pressForContextMenu(_ source: XCUIElement, horizontalFraction: CGFloat = 0.5,
                             file: StaticString = #filePath, line: UInt = #line, native: () -> Void) {
        guard Self.usesSimulatorTouch else { return native() }
        sendTouch(to: source, horizontalFraction: horizontalFraction, duration: 1, file: file, line: line)
    }

    func tapContextMenuItem(_ item: XCUIElement, file: StaticString = #filePath, line: UInt = #line) {
        guard Self.usesSimulatorTouch else { return item.tap() }
        sendTouch(to: item, duration: 0.11, file: file, line: line)
    }

    func tapAfterTyping(_ item: XCUIElement, file: StaticString = #filePath, line: UInt = #line) {
        // On iPad the wait can persist across every subsequent sheet, even after keyboard dismissal.
        guard Self.usesSimulatorTouch, UIDevice.current.userInterfaceIdiom == .pad else { return item.tap() }
        sendTouch(to: item, duration: 0.11, file: file, line: line)
    }

    // A Pinyin keyboard can keep Latin text marked until its exact candidate is selected.
    func typeSettingsSearch(_ text: String, into field: XCUIElement,
                            file: StaticString = #filePath, line: UInt = #line) {
        guard Self.usesSimulatorTouch, UIDevice.current.userInterfaceIdiom == .pad else {
            return field.typeText(text)
        }
        guard keyboards.firstMatch.waitForExistence(timeout: 5),
              buttons["清除搜索"].waitForNonExistence(timeout: 4),
              field.identifier == "commandPalette.search", field.isHittable, field.isEnabled,
              state == .runningForeground else {
            return XCTFail("Expected the empty command palette with a visible keyboard", file: file, line: line)
        }
        if Self.usesPinyin {
            sendSimulatorInput([field.identifier, text], action: "pinyin", file: file, line: line)
        } else {
            sendSimulatorInput(text, action: "keys", file: file, line: line)
        }
        XCTAssertEqual(field.value as? String, text, file: file, line: line)
    }

    // XCTest may wait for keyboard minimization before and after typeText on iPad.
    // On a managed Pinyin simulator commit short phrases through the visible keyboard.
    // Verify each prefix before sending more keys. Never retype a partial composition.
    func typePinyinFixture(_ phrases: [String], into field: XCUIElement,
                           file: StaticString = #filePath, line: UInt = #line) {
        guard Self.usesSimulatorTouch, UIDevice.current.userInterfaceIdiom == .pad,
              Self.usesPinyin else {
            return field.typeText(phrases.joined())
        }
        var expected = ""
        for phrase in phrases {
            guard keyboards.firstMatch.waitForExistence(timeout: 5),
                  field.isEnabled, field.isHittable, state == .runningForeground else {
                return XCTFail("Expected the editor and onscreen keyboard", file: file, line: line)
            }
            sendSimulatorInput([field.identifier, phrase], action: "pinyin", file: file, line: line)
            expected += phrase
            XCTAssertEqual(field.value as? String, expected, file: file, line: line)
        }
    }

    private static var usesPinyin: Bool {
        ProcessInfo.processInfo.environment["FUGUE_SIMULATOR_PINYIN"] == "1"
    }

    private static var usesSimulatorTouch: Bool {
        #if targetEnvironment(simulator)
        ProcessInfo.processInfo.environment["FUGUE_SIMULATOR_TOUCH"] == "1"
        #else
        false
        #endif
    }

    private func sendTouch(to item: XCUIElement, horizontalFraction: CGFloat = 0.5, duration: CGFloat,
                           file: StaticString, line: UInt) {
        guard state == .runningForeground, item.wait(for: \.isHittable, toEqual: true, timeout: 5),
              item.isEnabled else {
            return XCTFail("Expected a hittable control in the foreground app", file: file, line: line)
        }
        let rect = item.frame
        // AXe uses the current interface orientation. XCUICoordinate.screenPoint can be in portrait.
        let point = CGPoint(x: rect.minX + rect.width * horizontalFraction, y: rect.midY)
        let window = frame
        guard rect.contains(point), window.contains(point), rect == item.frame, state == .runningForeground else {
            return XCTFail("Moving or offscreen control at \(point) in \(rect)", file: file, line: line)
        }
        let values = [point.x, point.y, window.width, window.height, duration]
        sendSimulatorInput(values, action: "touch", file: file, line: line)
    }

    private func sendSimulatorInput(_ values: some Encodable, action: String, file: StaticString, line: UInt) {
        // Only the UI test runner's temporary directory is shared with the foreground launcher.
        // Never retry an unacknowledged input. It may already have changed the screen.
        let token = UUID().uuidString
        let request = FileManager.default.temporaryDirectory.appendingPathComponent("fugue-\(token)")
        let response = request.appendingPathExtension("done")
        defer {
            try? FileManager.default.removeItem(at: request)
            try? FileManager.default.removeItem(at: response)
        }
        do {
            try JSONEncoder().encode(values).write(to: request, options: .atomic)
            try XCTContext.runActivity(named: "Fugue simulator \(action) \(token)") { _ in
                let deadline = ProcessInfo.processInfo.systemUptime + 20
                while !FileManager.default.fileExists(atPath: response.path),
                      ProcessInfo.processInfo.systemUptime < deadline {
                    RunLoop.current.run(until: Date().addingTimeInterval(0.05))
                }
                let reply = try String(contentsOf: response, encoding: .utf8)
                XCTAssertEqual(reply, "ok", "Simulator input failed", file: file, line: line)
            }
            XCTAssertEqual(state, .runningForeground, file: file, line: line)
        } catch {
            XCTFail("Could not complete simulator input: \(error)", file: file, line: line)
        }
    }
}
