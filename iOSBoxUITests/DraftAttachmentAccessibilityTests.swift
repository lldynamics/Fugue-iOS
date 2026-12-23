import XCTest

@MainActor
final class DraftAttachmentAccessibilityTests: XCTestCase {
    func testSimplifiedChinese() throws {
        try checkDraft("zh-Hans", locale: "zh_CN", preview: "预览附件 %@", remove: "移除附件 %@")
    }

    func testTraditionalChinese() throws {
        try checkDraft("zh-Hant", locale: "zh_TW", preview: "預覽附件 %@", remove: "移除附件 %@")
    }

    func testJapanese() throws {
        try checkDraft("ja", locale: "ja_JP", preview: "添付ファイル %@ をプレビュー", remove: "添付ファイル %@ を削除")
    }

    func testEnglish() throws {
        try checkDraft("en", locale: "en_GB", preview: "Preview attachment %@", remove: "Remove attachment %@")
    }

    func testAmericanEnglish() throws {
        try checkDraft("en-US", locale: "en_US", preview: "Preview attachment %@", remove: "Remove attachment %@")
    }

    private func checkDraft(_ language: String, locale: String, preview: String, remove: String) throws {
        continueAfterFailure = false
        let pad = UIDevice.current.userInterfaceIdiom == .pad
        let original = XCUIDevice.shared.orientation
        if pad {
            XCUIDevice.shared.orientation = .landscapeLeft
            addTeardownBlock { @MainActor in XCUIDevice.shared.orientation = original }
        }
        let file = "走访記録-" + String(repeating: "山路と川-FieldNotes-", count: 8) + "🌱-2026.pdf"
        let app = XCUIApplication()
        app.launchArguments = [
            "-ui-test-workspaces", "-AppleLanguages", "(\(language))", "-AppleLocale", locale,
            "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"
        ]
        if pad { app.launchArguments.append("-ui-test-dark-appearance") }
        app.launchEnvironment["UI_TEST_DRAFT_ATTACHMENT_NAME"] = file
        app.launch()
        // Identifier subscripts reject strings over 128 characters. Match the entire spoken label.
        func button(_ format: String) -> XCUIElement {
            let label = format.replacingOccurrences(of: "%@", with: file)
            return app.buttons.matching(NSPredicate(format: "label == %@", label)).firstMatch
        }
        let open = button(preview)
        let discard = button(remove)
        if !pad {
            let draft = app.buttons["inbox.resume"]
            XCTAssertTrue(draft.waitForExistence(timeout: 8))
            draft.tap()
        } else if !open.exists {
            let draft = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "走访笔记整理成三个要点")).firstMatch
            XCTAssertTrue(draft.waitForExistence(timeout: 8))
            draft.tap()
        }
        XCTAssertTrue(open.waitForExistence(timeout: 8))
        let delivery = ["zh-Hans": "自动匹配模型", "zh-Hant": "自動配對模型",
                        "ja": "モデルに合わせて自動選択"][language] ?? "Model Default"
        let spokenDetail = try XCTUnwrap(open.value as? String)
        XCTAssertTrue(spokenDetail.hasPrefix(delivery + " · "), spokenDetail)
        XCTAssertGreaterThan(spokenDetail.count, delivery.count + 3)
        let editor = app.descendants(matching: .any).matching(identifier: "chatComposer.input").firstMatch
        var expectedDraft = "帮我把这份走访笔记整理成三个要点。"
        XCTAssertEqual(editor.value as? String, expectedDraft)
        if !pad {
            let keyboard = app.keyboards.firstMatch
            XCTAssertTrue(keyboard.waitForExistence(timeout: 5))
            // A focused field can expose an entire keyboard below the screen.
            // Its minY would then let the layout checks pass without covering the composer.
            let window = app.windows.firstMatch.frame
            let onScreen = NSPredicate { _, _ in
                guard keyboard.exists else { return false }
                let frame = keyboard.frame
                return !frame.isEmpty && window.contains(CGPoint(x: frame.midX, y: frame.midY))
            }
            let shown = XCTNSPredicateExpectation(predicate: onScreen, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [shown], timeout: 5), .completed,
                           "Expected the software keyboard in \(window), found \(keyboard.exists ? keyboard.frame : .null)")
            if language.hasPrefix("en") {
                // Exercise a bilingual edit with the English keyboard and its live predictions.
                editor.typeText(" Notes for the tri")
                let lastKey = keyboard.keys["p"]
                XCTAssertTrue(lastKey.wait(for: \.isHittable, toEqual: true, timeout: 5))
                lastKey.tap()
                expectedDraft += " Notes for the trip"
                XCTAssertEqual(editor.value as? String, expectedDraft)
            }
            let navigation = app.navigationBars.firstMatch
            XCTAssertTrue(navigation.exists)
            XCTAssertGreaterThanOrEqual(open.frame.minY, navigation.frame.maxY - 0.5)
            XCTAssertLessThanOrEqual(editor.frame.maxY, keyboard.frame.minY + 0.5)
            let connect = app.buttons["chatComposer.model"]
            XCTAssertTrue(editor.isHittable && connect.isHittable)
            XCTAssertGreaterThanOrEqual(connect.frame.height.rounded(), 44)
            if language.hasPrefix("en") { XCTAssertEqual(connect.label, "Connect a Model") }
            let button = connect.frame
            var clipped: [String] = []
            try app.performAccessibilityAudit(for: .textClipped) { issue in
                guard let element = issue.element else { return true }
                let frame = element.frame
                if element.identifier == "chatComposer.model" || button.contains(CGPoint(x: frame.midX, y: frame.midY)) {
                    clipped.append("\(element.label) · \(issue.compactDescription)")
                }
                return true
            }
            XCTAssertTrue(clipped.isEmpty, clipped.joined(separator: "\n"))
        }
        XCTAssertTrue(open.isHittable && discard.isHittable)
        XCTAssertLessThanOrEqual(open.frame.maxX, discard.frame.minX + 0.5)
        if pad && app.frame.width >= 1024 {
            XCTAssertGreaterThanOrEqual(open.frame.width, 340)
        }
        for control in [open, discard] {
            XCTAssertGreaterThanOrEqual(control.frame.minX, app.frame.minX)
            XCTAssertLessThanOrEqual(control.frame.maxX, app.frame.maxX)
            XCTAssertGreaterThanOrEqual(control.frame.width.rounded(), 44)
            XCTAssertGreaterThanOrEqual(control.frame.height.rounded(), 44)
        }
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = "Attachment \(language)"
        shot.lifetime = .keepAlways
        add(shot)
        try app.performAccessibilityAudit(for: .sufficientElementDescription)
        discard.tap()
        XCTAssertTrue(discard.waitForNonExistence(timeout: 5))
        XCTAssertFalse(open.exists)
        XCTAssertEqual(editor.value as? String, expectedDraft)
    }
}
