import XCTest

@MainActor
final class ReadingAndBallotFlowTests: XCTestCase {
    private func launch(personas: Bool = false, sourceLayout: Bool = false, showHistory: Bool = true,
                        padOrientation: UIDeviceOrientation = .landscapeLeft, extraArguments: [String] = []) -> XCUIApplication {
        continueAfterFailure = false
        let original = XCUIDevice.shared.orientation
        if UIDevice.current.userInterfaceIdiom == .pad {
            XCUIDevice.shared.orientation = padOrientation
            addTeardownBlock { @MainActor in XCUIDevice.shared.orientation = original }
        }
        let app = XCUIApplication()
        app.launchArguments = ["-ui-test-workspaces", "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        if personas { app.launchArguments.append("-ui-test-personas") }
        if sourceLayout { app.launchArguments.append("-ui-test-source-layout") }
        app.launchArguments += extraArguments
        app.launch()
        if showHistory { app.openWorkspaceDrawerIfNeeded() }
        else if UIDevice.current.userInterfaceIdiom == .phone { app.buttons["inbox.resume"].tap() }
        return app
    }

    private func capture(_ name: String) {
        let image = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        image.name = name
        image.lifetime = .keepAlways
        add(image)
    }

    func testOpenSavedWritingWorkspaceAndCancelSetup() {
        let app = launch()
        let draft = app.buttons.matching(NSPredicate(format: "label CONTAINS %@ AND label CONTAINS %@", "草稿", "走访笔记整理成三个要点")).firstMatch
        XCTAssertTrue(draft.waitForExistence(timeout: 8), app.debugDescription)
        capture("Draft shown in chat history")
        let input = app.descendants(matching: .any).matching(identifier: "chatComposer.input").firstMatch
        if UIDevice.current.userInterfaceIdiom == .phone || !input.isHittable { draft.tap() }
        XCTAssertTrue(input.waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertEqual(input.value as? String, "帮我把这份走访笔记整理成三个要点。")
        XCTAssertEqual(app.buttons.matching(identifier: "chatComposer.model").count, 1)
        if UIDevice.current.userInterfaceIdiom == .pad {
            XCTAssertTrue(draft.label.hasPrefix("帮我把这份走访笔记整理成三个要点。"), draft.label)
            XCTAssertFalse(app.staticTexts["今晚想推演什么问题？"].exists)
            XCTAssertTrue(app.staticTexts["草稿已保存在本机"].exists)
        }
        if UIDevice.current.userInterfaceIdiom == .phone {
            let model = app.buttons["chatComposer.model"]
            XCTAssertTrue(model.label.contains("连接模型"), model.label)
            XCTAssertTrue(app.staticTexts["chatComposer.connectionHint"].exists)
            XCTAssertFalse(app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "思考 ·")).firstMatch.exists)
            app.buttons["添加附件与能力"].tap()
            XCTAssertTrue(app.buttons["chatComposer.webMode"].waitForExistence(timeout: 5))
            XCTAssertFalse(app.buttons["chatComposer.thinkingMenu"].exists)
            app.buttons["收起工具面板"].tap()
            verifyModelPosition(model, in: app, tabletTopFraction: 0.25)
        }
        capture("Writing-workspace")
        app.buttons["chatComposer.model"].tap()
        app.navigationBars["连接模型"].buttons["取消"].tap()
        XCTAssertEqual(input.value as? String, "帮我把这份走访笔记整理成三个要点。")
    }

    func testPadSidebarKeepsWorkspaceTabsVisibleAndOffersBatchManagement() throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .pad)
        let app = launch()
        func checkTabs() {
            for id in ["pad.space.chat", "pad.space.bookshelf", "资料库"] {
                XCTAssertTrue(app.buttons[id].wait(for: \.isHittable, toEqual: true, timeout: 5), id)
            }
        }
        checkTabs()
        app.terminate()
        app.launch()
        app.openWorkspaceDrawerIfNeeded()
        checkTabs()
        app.buttons["pad.history.menu"].tap()
        let batch = app.descendants(matching: .any).matching(identifier: "pad.history.batch").firstMatch
        XCTAssertTrue(batch.waitForExistence(timeout: 5), app.debugDescription)
        batch.tap()
        let done = app.buttons["完成"]
        XCTAssertTrue(done.isHittable)
        done.tap()
        XCTAssertTrue(app.buttons["pad.history.menu"].isHittable)
    }

    func testChoosingAvailableModelUpdatesDraftAndThinkingMenu() throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .phone)
        let app = launch(personas: true, extraArguments: ["-iosbox.pref.simpleDailyMode", "NO"])
        let draft = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "走访笔记整理成三个要点")).firstMatch
        draft.tap()
        let model = app.buttons["chatComposer.model"]
        XCTAssertTrue(model.waitForExistence(timeout: 5))
        XCTAssertTrue(model.label.contains("选择模型"), model.label)
        XCTAssertFalse(app.staticTexts["chatComposer.connectionHint"].exists)
        let drawer = app.buttons["添加附件与能力"]
        let thinking = app.buttons["chatComposer.thinkingMenu"]
        drawer.tap()
        XCTAssertTrue(app.buttons["chatComposer.webMode"].exists)
        XCTAssertFalse(thinking.exists)
        app.buttons["收起工具面板"].tap()
        model.tap()
        app.buttons["modelPicker.select.sample-b"].firstMatch.tap()
        XCTAssertTrue(model.label.contains("sample-b"), model.label)
        let input = app.descendants(matching: .any).matching(identifier: "chatComposer.input").firstMatch
        XCTAssertEqual(input.value as? String, "帮我把这份走访笔记整理成三个要点。")
        drawer.tap()
        XCTAssertTrue(thinking.waitForExistence(timeout: 5))
        app.buttons["收起工具面板"].tap()
        model.tap()
        app.buttons["modelPicker.select.sample-a"].firstMatch.tap()
        XCTAssertTrue(model.label.contains("sample-a"), model.label)
        XCTAssertFalse(app.staticTexts["chatComposer.connectionHint"].exists)
        XCTAssertEqual(input.value as? String, "帮我把这份走访笔记整理成三个要点。")
    }

    func testSendReviewShowsRecipientsAndMemoryAndCancelKeepsDraft() {
        let app = launch(personas: true, showHistory: false,
                         extraArguments: ["-ui-test-model-details", "-ui-test-review-memory"])
        let input = tapWritingDraftControl(app.buttons["chatComposer.model"], in: app)
        let target = app.buttons["modelPicker.select.sample-a"].firstMatch
        XCTAssertTrue(target.wait(for: \.isHittable, toEqual: true, timeout: 8), app.debugDescription)
        target.tap()
        let send = app.buttons["chatComposer.send"]
        XCTAssertTrue(send.wait(for: \.isHittable, toEqual: true, timeout: 8), app.debugDescription)
        tapAfterKeyboardLayout(send, beside: input, in: app, writingDraft: true)
        let review = app.navigationBars["发送前确认"]
        XCTAssertTrue(review.waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertTrue(app.buttons["sendReview.confirm"].exists)
        XCTAssertTrue(app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "sample-a")).firstMatch.exists)
        let memories = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "个人记忆")).firstMatch
        XCTAssertTrue(memories.isHittable, app.debugDescription)
        memories.tap()
        let toggle = app.switches.matching(NSPredicate(format: "label CONTAINS %@", "走访笔记优先记录原话")).firstMatch
        XCTAssertTrue(toggle.waitForExistence(timeout: 5), app.debugDescription)
        let control = toggle.switches.firstMatch.exists ? toggle.switches.firstMatch : toggle
        XCTAssertTrue(control.wait(for: \.isHittable, toEqual: true, timeout: 5))
        XCTAssertEqual(control.value as? String, "1")
        control.tap()
        wait(for: [XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", "0"), object: toggle)], timeout: 5)
        XCTAssertEqual(control.value as? String, "0")
        capture("Review with memory excluded")
        review.buttons["取消"].tap()
        XCTAssertTrue(review.waitForNonExistence(timeout: 5))
        XCTAssertEqual(input.value as? String, "帮我把这份走访笔记整理成三个要点。")
    }

    func testWritingEditorOnlyOffersSingleModelPicker() {
        let app = launch(personas: true, showHistory: false,
                         extraArguments: ["-ui-test-model-details", "-iosbox.pref.simpleDailyMode", "YES"])
        let input = tapWritingDraftControl(app.buttons["chatComposer.model"], in: app)
        let picker = app.navigationBars["切换对话模型"]
        XCTAssertTrue(picker.waitForExistence(timeout: 8), app.debugDescription)
        picker.buttons["关闭"].tap()
        XCTAssertFalse(app.buttons["chatComposer.compareModels"].exists)
        XCTAssertEqual(input.value as? String, "帮我把这份走访笔记整理成三个要点。")
    }

    func testModelPickerExplainsUnconfiguredPrices() {
        let app = launch(personas: true, showHistory: false, extraArguments: ["-ui-test-model-details"])
        let input = tapWritingDraftControl(app.buttons["chatComposer.model"], in: app)
        let picker = app.navigationBars["切换对话模型"]
        XCTAssertTrue(picker.waitForExistence(timeout: 8), app.debugDescription)
        let price = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "单价未完整设置")).firstMatch
        XCTAssertTrue(price.waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@ AND label CONTAINS %@", "USD 输入", "输出")).firstMatch.exists)
        XCTAssertTrue(app.staticTexts["识图（本地标记）"].exists)
        XCTAssertTrue(app.staticTexts["思考（本地标记）"].exists)
        XCTAssertFalse(app.staticTexts["显示已保存的模型。"].exists)
        let explanation = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "模型能力可能根据名称推测")).firstMatch
        XCTAssertFalse(explanation.exists)
        let info = app.buttons["modelPicker.info.sample-a"].firstMatch
        XCTAssertTrue(info.waitForExistence(timeout: 5), app.debugDescription)
        info.tap()
        let inspector = app.navigationBars["模型详情与测速"]
        XCTAssertTrue(inspector.waitForExistence(timeout: 5), app.debugDescription)
        inspector.buttons["完成"].tap()
        let help = app.buttons["modelPicker.pricingHelp"]
        XCTAssertTrue(help.waitForExistence(timeout: 5), app.debugDescription)
        help.tap()
        XCTAssertTrue(explanation.waitForExistence(timeout: 5), app.debugDescription)
        capture("Model details in picker")
        picker.buttons["关闭"].tap()
        XCTAssertEqual(input.value as? String, "帮我把这份走访笔记整理成三个要点。")
    }

    private func tapWritingDraftControl(_ control: XCUIElement, in app: XCUIApplication) -> XCUIElement {
        let expected = "帮我把这份走访笔记整理成三个要点。"
        let input = app.descendants(matching: .any).matching(identifier: "chatComposer.input").firstMatch
        if UIDevice.current.userInterfaceIdiom == .pad, !input.exists || input.value as? String != expected {
            let row = app.buttons.matching(NSPredicate(format: "label CONTAINS %@ AND label CONTAINS %@",
                                                      "草稿", "走访笔记整理成三个要点")).firstMatch
            if !row.isHittable { app.openWorkspaceDrawerIfNeeded() }
            XCTAssertTrue(row.waitForExistence(timeout: 8), app.debugDescription)
            row.tap()
        }
        let loaded = NSPredicate(format: "exists == true AND hittable == true AND value == %@", expected)
        wait(for: [XCTNSPredicateExpectation(predicate: loaded, object: input)], timeout: 10)
        input.tap()
        // Wait for each edit to reach the accessibility tree before checking the restored draft.
        input.typeText("x")
        let edited = NSPredicate(format: "value CONTAINS %@", "x")
        wait(for: [XCTNSPredicateExpectation(predicate: edited, object: input)], timeout: 5)
        input.typeText(XCUIKeyboardKey.delete.rawValue)
        // Query the restored text on its own. The keyboard can be relaying out the
        // composer while the accessibility service resolves the edit.
        let restored = NSPredicate(format: "value == %@", expected)
        wait(for: [XCTNSPredicateExpectation(predicate: restored, object: input)], timeout: 5)
        XCTAssertTrue(input.exists && input.isHittable)
        XCTAssertEqual(input.value as? String, expected)
        tapAfterKeyboardLayout(control, beside: input, in: app, writingDraft: true)
        return input
    }

    private func tapAfterKeyboardLayout(_ control: XCUIElement, beside input: XCUIElement, in app: XCUIApplication,
                                        writingDraft: Bool = false) {
        var previousLayout: [CGRect]?
        let settled = NSPredicate { _, _ in
            guard input.isHittable, control.exists, control.isHittable else {
                previousLayout = nil
                return false
            }
            let window = app.frame
            let keyboard = app.keyboards.firstMatch
            let keyboardFrame = keyboard.exists ? keyboard.frame.intersection(window) : CGRect.null
            let button = control.frame
            let center = CGPoint(x: button.midX, y: button.midY)
            guard window.contains(center), !keyboardFrame.contains(center) else {
                previousLayout = nil
                return false
            }
            let layout = [input.frame, button, keyboardFrame]
            defer { previousLayout = layout }
            return layout == previousLayout
        }
        wait(for: [XCTNSPredicateExpectation(predicate: settled, object: nil)], timeout: 12)
        if writingDraft && UIDevice.current.userInterfaceIdiom == .pad {
            let keyboard = app.keyboards.firstMatch
            if keyboard.exists {
                XCTAssertLessThanOrEqual(control.frame.maxY, keyboard.frame.minY)
            }
            capture("Draft model above keyboard")
        }
        // Use the observed position. XCUIElement.tap() can scroll a toolbar or composer
        // control after the keyboard moves and compute an offscreen hit point.
        let button = control.frame
        app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: button.midX - app.frame.minX,
                                                                        dy: button.midY - app.frame.minY)).tap()
    }

    func testComposerUsesOneWebMenuAndOneVoiceMenu() {
        let app = launch(personas: true, showHistory: false, extraArguments: ["-ui-test-model-details"])
        let drawer = app.buttons["添加附件与能力"]
        XCTAssertTrue(drawer.waitForExistence(timeout: 8), app.debugDescription)
        drawer.tap()

        let web = app.buttons["chatComposer.webMode"]
        XCTAssertTrue(web.waitForExistence(timeout: 5))
        web.tap()
        app.buttons["搜索"].tap()
        XCTAssertTrue(web.label.contains("联网"))
        web.tap()
        app.buttons["关闭搜索"].tap()
        XCTAssertEqual(web.label, "联网")

        // The iPad popover covers the microphone even though it remains in the hierarchy.
        let close = app.buttons["收起工具面板"]
        XCTAssertTrue(close.wait(for: \.isHittable, toEqual: true, timeout: 5))
        close.tap()
        XCTAssertTrue(web.waitForNonExistence(timeout: 5))
        let voice = app.buttons["chatComposer.voice"]
        XCTAssertTrue(voice.wait(for: \.isHittable, toEqual: true, timeout: 5))
        voice.tap()
        XCTAssertTrue(app.buttons["语音输入"].waitForExistence(timeout: 5))
        app.buttons["chatComposer.liveCall"].tap()
        let call = app.navigationBars["实时通话"]
        XCTAssertTrue(call.waitForExistence(timeout: 8), app.debugDescription)
        call.buttons["关闭"].tap()
        XCTAssertTrue(voice.waitForExistence(timeout: 5))
        voice.tap()
        app.buttons["音频纪要"].tap()
        XCTAssertTrue(app.navigationBars["录音与音频转会议纪要"].waitForExistence(timeout: 8))
    }

    private func waitForReadingParagraph(_ paragraph: XCUIElement) {
        // The reader can finish restoring its scroll position after the paragraph first appears.
        var previous: CGRect?
        let settled = NSPredicate { _, _ in
            guard paragraph.isHittable else {
                previous = nil
                return false
            }
            let frame = paragraph.frame
            defer { previous = frame }
            return !frame.isEmpty && frame == previous
        }
        wait(for: [XCTNSPredicateExpectation(predicate: settled, object: nil)], timeout: 8)
    }

    private func pressReadingParagraph(_ paragraph: XCUIElement, in app: XCUIApplication) {
        waitForReadingParagraph(paragraph)
        let frame = paragraph.frame
        let window = app.frame
        let fraction: CGFloat = 0.13
        let point = CGPoint(x: frame.minX + frame.width * fraction, y: frame.midY)
        XCTAssertTrue(window.contains(point))
        app.pressForContextMenu(paragraph, horizontalFraction: fraction) {
            app.coordinate(withNormalizedOffset: .zero)
                .withOffset(CGVector(dx: point.x - window.minX, dy: point.y - window.minY))
                .press(forDuration: 1.0)
        }
    }

    func testPadDraggingParagraphWithShortPressKeepsCitation() throws {
        try checkParagraphDrop(hold: 0.36)
    }

    func testPadDraggingParagraphAfterLongPressKeepsCitation() throws {
        try checkParagraphDrop(hold: 0.8)
    }

    private func openPadReadingParagraph() throws -> (XCUIApplication, XCUIElement) {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .pad)
        let app = launch(padOrientation: .portrait)
        app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "山路手记")).firstMatch.tap()
        if app.buttons["reading.open"].exists { app.buttons["reading.open"].tap() }
        let paragraph = app.staticTexts["reading.paragraph.0"]
        XCTAssertTrue(paragraph.waitForExistence(timeout: 8))
        XCTAssertEqual(paragraph.label, "山路从村口开始。")
        return (app, paragraph)
    }

    private func checkParagraphDrop(hold: TimeInterval) throws {
        let (app, paragraph) = try openPadReadingParagraph()
        let input = app.descendants(matching: .any).matching(identifier: "chatComposer.input").firstMatch
        let quote = app.staticTexts["chatComposer.quote"]
        let send = app.buttons["chatComposer.send"]
        XCTAssertTrue(input.waitForExistence(timeout: 8))
        XCTAssertTrue(input.isHittable)
        XCTAssertFalse(send.isEnabled)
        XCTAssertFalse(quote.exists)
        waitForReadingParagraph(paragraph)

        // Drop into the composer padding so the text field cannot accept a plain-text copy.
        let from = paragraph.coordinate(withNormalizedOffset: CGVector(dx: 0.13, dy: 0.5))
        let top = (input.frame.minY + send.frame.minY) / 2
        let to = app.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: input.frame.midX - app.frame.minX, dy: top - app.frame.minY))
        from.press(forDuration: hold, thenDragTo: to, withVelocity: .slow, thenHoldForDuration: 0.65)
        XCTAssertTrue(quote.waitForExistence(timeout: 6), app.debugDescription)
        XCTAssertTrue(quote.label.hasPrefix("山路从村口开始。") && quote.label.contains("山路手记") &&
                      quote.label.contains("启程"), quote.label)
        XCTAssertFalse(app.buttons["摘录与批注"].exists)
        XCTAssertFalse(app.textViews["reading.noteText"].exists)
        capture("reading-quote-drop-\(hold)")
    }

    func testPadParagraphMenuDestinations() throws {
        let (app, paragraph) = try openPadReadingParagraph()
        func choose(_ title: String) {
            pressReadingParagraph(paragraph, in: app)
            let item = app.buttons[title]
            XCTAssertTrue(item.waitForExistence(timeout: 5), app.debugDescription)
            app.tapContextMenuItem(item)
        }

        choose("深度阅读")
        let deepReading = app.navigationBars["深度阅读"]
        XCTAssertTrue(deepReading.waitForExistence(timeout: 6))
        XCTAssertTrue(app.buttons["reading.prepareDraft"].wait(for: \.isEnabled, toEqual: true, timeout: 5))
        XCTAssertTrue(app.staticTexts["山路从村口开始。"].exists)
        deepReading.buttons["取消"].tap()
        XCTAssertTrue(deepReading.waitForNonExistence(timeout: 5))

        choose("用这段练习")
        let practice = app.navigationBars["用这段练习"]
        XCTAssertTrue(practice.waitForExistence(timeout: 6))
        let material = app.descendants(matching: .any).matching(identifier: "study.material.text").firstMatch
        XCTAssertEqual(material.value as? String, "山路从村口开始。")
        XCTAssertTrue(app.staticTexts["《山路手记》 · 启程"].exists)
        practice.buttons["完成"].tap()
        XCTAssertTrue(practice.waitForNonExistence(timeout: 5))

        let quote = app.staticTexts["chatComposer.quote"]
        XCTAssertFalse(quote.exists)
        choose("引用这段")
        XCTAssertTrue(quote.waitForExistence(timeout: 6))
        XCTAssertTrue(quote.label.hasPrefix("山路从村口开始。") && quote.label.contains("山路手记") &&
                      quote.label.contains("启程"), quote.label)
    }

    func testSaveParagraphNoteAndReturnToItsOriginalPassage() throws {
        let app = launch()
        app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "山路手记")).firstMatch.tap()
        if app.buttons["reading.open"].exists { app.buttons["reading.open"].tap() }
        let notes = app.buttons["reading.notes"]
        XCTAssertTrue(notes.waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertTrue(notes.isHittable)
        XCTAssertGreaterThanOrEqual(notes.frame.width, 44)
        XCTAssertGreaterThanOrEqual(notes.frame.height, 44)
        let paragraph = app.staticTexts["reading.paragraph.0"]
        XCTAssertTrue(paragraph.waitForExistence(timeout: 8))
        XCTAssertEqual(paragraph.label, "山路从村口开始。")
        pressReadingParagraph(paragraph, in: app)
        let savePassage = app.buttons["摘录与批注"]
        XCTAssertTrue(savePassage.waitForExistence(timeout: 5), app.debugDescription)
        app.tapContextMenuItem(savePassage)
        let note = app.descendants(matching: .any).matching(identifier: "reading.noteText").firstMatch
        XCTAssertTrue(note.waitForExistence(timeout: 6))
        note.tap()
        app.typePinyinFixture(["A", " walking", " route"], into: note)
        let editor = app.navigationBars["摘录与批注"]
        let save = editor.buttons["保存"]
        waitForSettledKeyboard(in: app, nextTo: save)
        XCTAssertTrue(save.wait(for: \.isHittable, toEqual: true, timeout: 6))
        save.tap()
        XCTAssertTrue(editor.waitForNonExistence(timeout: 6), app.debugDescription)
        XCTAssertTrue(notes.waitForExistence(timeout: 6))
        notes.tap()
        let entry = app.staticTexts["A walking route"]
        XCTAssertTrue(entry.waitForExistence(timeout: 6), app.debugDescription)
        XCTAssertTrue(app.staticTexts["山路从村口开始。"].exists)
        XCTAssertTrue(app.staticTexts["启程"].exists)
        app.buttons["回到原文"].tap()
        let highlight = app.staticTexts["reading.highlight"]
        XCTAssertTrue(highlight.waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertTrue(highlight.label.contains("山路从村口开始。"))

        pressReadingParagraph(highlight, in: app)
        app.tapContextMenuItem(app.buttons["选择文本"])
        let selectedText = app.textViews["reading.selectText"]
        XCTAssertTrue(selectedText.waitForExistence(timeout: 6), app.debugDescription)
        let saveSelection = app.buttons["reading.saveSelection"]
        XCTAssertFalse(saveSelection.isEnabled)
        selectedText.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: 36, dy: 25)).press(forDuration: 1)
        XCTAssertTrue(saveSelection.isEnabled, app.debugDescription)
        saveSelection.tap()
        let selectedExcerpt = app.staticTexts["reading.noteExcerpt"]
        XCTAssertTrue(selectedExcerpt.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertFalse(selectedExcerpt.label.isEmpty)
        XCTAssertLessThan(selectedExcerpt.label.count, "山路从村口开始。".count)
        XCTAssertTrue("山路从村口开始。".contains(selectedExcerpt.label))
        XCTAssertTrue(save.wait(for: \.isHittable, toEqual: true, timeout: 6))
        save.tap()
        XCTAssertTrue(editor.waitForNonExistence(timeout: 6), app.debugDescription)
        notes.tap()
        XCTAssertTrue(app.buttons["回到原文"].firstMatch.waitForExistence(timeout: 6))
        XCTAssertEqual(app.buttons.matching(identifier: "回到原文").count, 2)
        capture("Reading notebook with a paragraph and a selected passage")
    }

    func testReturnToShelfAndStartAReadingConversation() {
        let app = launch()
        app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "山路手记")).firstMatch.tap()
        if app.buttons["reading.open"].exists { app.buttons["reading.open"].tap() }
        let chapters = app.buttons["reading.chapters"]
        XCTAssertTrue(chapters.waitForExistence(timeout: 8), app.debugDescription)
        let next = app.buttons["reading.nextChapter"]
        XCTAssertTrue(next.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertTrue(next.label.contains("溪边的旧路"))
        capture("Next chapter at the end of the text")
        next.tap()
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "退回石阶下")).firstMatch.waitForExistence(timeout: 5))
        let location = app.staticTexts["reading.location"]
        XCTAssertTrue(location.label.contains("山路手记"), location.label)
        XCTAssertTrue(location.label.contains("溪边的旧路"), location.label)
        XCTAssertFalse(next.exists)
        let shelf = app.buttons["reading.bookshelf"]
        XCTAssertTrue(shelf.waitForExistence(timeout: 8), app.debugDescription)
        shelf.tap()
        let read = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "继续阅读《")).firstMatch
        XCTAssertTrue(read.waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertTrue(app.staticTexts["shelf.progress"].label.contains("溪边的旧路"), app.debugDescription)
        read.tap()
        XCTAssertTrue(app.buttons["reading.chapters"].waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "退回石阶下")).firstMatch.waitForExistence(timeout: 5), app.debugDescription)
        let close = app.navigationBars["原文"].buttons["完成"]
        if UIDevice.current.userInterfaceIdiom == .phone {
            XCTAssertLessThan(close.frame.midY, app.frame.height * 0.2, "从书架续读应使用整页")
        }
        if close.exists { close.tap() }
        XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "chatComposer.input").firstMatch.waitForExistence(timeout: 5))
    }

    func testBeforeSendingShowsBoundBookAndAllowsSkippingIt() {
        let app = launch(personas: true)
        openReadingConversation(in: app)
        let sources = app.buttons["composer.knowledge"]
        XCTAssertTrue(sources.waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertTrue(sources.label.contains("山路手记"), sources.label)
        let model = app.buttons["chatComposer.model"]
        XCTAssertTrue(model.isHittable)
        verifyModelPosition(model, in: app, tabletTopFraction: 0.25)
        if app.buttons["reading.open"].exists {
            XCTAssertEqual(sources.frame.midY, app.buttons["reading.open"].frame.midY, accuracy: 5)
        }
        let input = app.descendants(matching: .any).matching(identifier: "chatComposer.input").firstMatch
        if UIDevice.current.userInterfaceIdiom == .phone {
            let question = app.staticTexts["作者怎样写出雨后的变化？"]
            XCTAssertTrue(question.isHittable)
            let gap = question.frame.minY - sources.frame.maxY
            XCTAssertGreaterThanOrEqual(gap, 0, "资料栏不应遮住首条消息")
            XCTAssertLessThan(gap, 80, "短对话应紧接资料栏")
            capture("Short conversation below source toolbar")
        }
        input.tap()
        input.typeText("draft")
        tapAfterKeyboardLayout(model, beside: input, in: app)
        let other = app.buttons["modelPicker.select.sample-b"].firstMatch
        XCTAssertTrue(other.waitForExistence(timeout: 8), app.debugDescription)
        let star = app.buttons["modelPicker.favorite.sample-b"].firstMatch
        let initialStarLabel = star.label
        other.tap()
        XCTAssertTrue(model.label.contains("sample-b"), model.label)
        XCTAssertEqual(input.value as? String, "draft")
        tapAfterKeyboardLayout(model, beside: input, in: app)
        XCTAssertTrue(star.waitForExistence(timeout: 5))
        XCTAssertEqual(star.label, initialStarLabel)
        app.navigationBars["切换对话模型"].buttons["关闭"].tap()

        sources.tap()
        let skip = app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "本次不使用知识库")).firstMatch
        XCTAssertTrue(skip.waitForExistence(timeout: 5))
        skip.tap()
        XCTAssertTrue(sources.label.contains("已关闭"), sources.label)
        sources.tap()
        app.buttons["管理参考资料"].tap()
        let library = app.navigationBars["本地参考知识库"]
        XCTAssertTrue(library.waitForExistence(timeout: 5))
        library.buttons["完成"].tap()
        XCTAssertTrue(sources.label.contains("已关闭"))
        XCTAssertEqual(input.value as? String, "draft")
    }

    func testLongChatOpensAtLastReplyAndReturnsToItAfterScrolling() {
        let isPad = UIDevice.current.userInterfaceIdiom == .pad
        let app = openLongTimeline(extra: isPad ? ["-ui-test-large-timeline"] : [])
        let timeline = app.scrollViews["chat.timeline"]
        let last = output("第\(isPad ? 500 : 16)轮回复：已记录溪水与石阶的变化。", in: timeline)
        let composer = app.descendants(matching: .any).matching(identifier: "chatComposer.input").firstMatch
        // The iPad text view exposes separate accessibility elements for its paragraph and text.
        // Check the actual text bounds within the unobscured viewport.
        let visible = NSPredicate { _, _ in
            guard last.exists, composer.exists else { return false }
            let frame = last.frame
            return !frame.isEmpty && timeline.frame.contains(frame) && frame.maxY <= composer.frame.minY
        }
        wait(for: [XCTNSPredicateExpectation(predicate: visible, object: nil)], timeout: 8)
        let latest = app.buttons["chat.latest"]
        XCTAssertFalse(latest.exists)
        if isPad {
            let from = timeline.coordinate(withNormalizedOffset: CGVector(dx: 0.45, dy: 0.4))
            let to = from.withOffset(CGVector(dx: 0, dy: 72))
            from.press(forDuration: 0.1, thenDragTo: to, withVelocity: .slow, thenHoldForDuration: 0.25)
            let previous = output("第499轮回复", in: timeline)
            XCTAssertTrue(previous.exists && timeline.frame.contains(previous.frame),
                          "A short first drag should stay within the last two turns")
        }
        for _ in 0..<4 where visible.evaluate(with: nil) { timeline.swipeDown(velocity: .slow) }
        XCTAssertFalse(visible.evaluate(with: nil))
        XCTAssertTrue(latest.waitForExistence(timeout: 5))
        if isPad {
            let earlier = timeline.buttons["chat.earlierPage"]
            for _ in 0..<16 {
                if earlier.exists && earlier.isHittable { break }
                timeline.swipeDown(velocity: .fast)
            }
            expectVisible(earlier)
            earlier.tap()
            expectVisible(output("第471次现场记录", in: timeline))
        }
        latest.tap()
        wait(for: [XCTNSPredicateExpectation(predicate: visible, object: nil)], timeout: 8)
        XCTAssertFalse(latest.exists)
        if isPad { capture("Reading split after returning to turn 500") }
    }

    func testRenderedFormulasKeepCopyControlsWhileScrolling() throws {
        let pad = UIDevice.current.userInterfaceIdiom == .pad
        var arguments = ["-ui-test-formula-appearance"]
        if !pad { arguments.append("-ui-test-dark-appearance") }
        let app = launch(personas: true, extraArguments: arguments)
        openReadingConversation(in: app)
        let timeline = app.scrollViews["chat.timeline"]
        let images = timeline.descendants(matching: .any).matching(identifier: "markdown.formula.rendered")
        let long = images.element(boundBy: 1)
        XCTAssertTrue(long.waitForExistence(timeout: 10))
        let copy = timeline.buttons.matching(identifier: "复制公式")
        XCTAssertEqual(copy.count, 2)
        let button = copy.element(boundBy: 1)
        let original = button.frame
        XCTAssertTrue(button.isHittable)
        // AX can return 43.99999999999994 pt for a 132-pixel target at 3x.
        // Check both edges in display pixels, retaining the full 44 pt requirement.
        let screen = try XCTUnwrap(XCUIScreen.main.screenshot().image.cgImage)
        let scale = (CGFloat(max(screen.width, screen.height)) / max(app.frame.width, app.frame.height)).rounded()
        XCTAssertGreaterThanOrEqual(scale, 1)
        XCTAssertGreaterThanOrEqual((original.maxX * scale).rounded() - (original.minX * scale).rounded(), 44 * scale)
        XCTAssertGreaterThanOrEqual((original.maxY * scale).rounded() - (original.minY * scale).rounded(), 44 * scale)
        let scroller = try XCTUnwrap(timeline.scrollViews.allElementsBoundByIndex.first {
            $0.frame.minY <= original.midY && $0.frame.maxY >= original.midY
        })
        XCTAssertLessThanOrEqual(scroller.frame.maxX, original.minX + 1)
        capture("Formula start")
        let start = long.frame
        scroller.swipeLeft()
        XCTAssertLessThan(long.frame.minX, start.minX - 20)
        XCTAssertEqual(button.frame.minX, original.minX, accuracy: 1)
        XCTAssertTrue(button.isHittable)
        capture("Formula end")
    }

    func testCodeBlockControlsInLightAndDark() {
        for dark in [false, true] {
            var arguments = ["-ui-test-code-appearance"]
            if dark { arguments.append("-ui-test-dark-appearance") }
            let app = launch(personas: true, extraArguments: arguments)
            openReadingConversation(in: app)
            let timeline = app.scrollViews["chat.timeline"]
            let toggle = timeline.buttons["显示行号"]
            let copy = timeline.buttons["复制代码"]
            XCTAssertTrue(toggle.waitForExistence(timeout: 8))
            XCTAssertFalse(toggle.isSelected)
            toggle.tap()
            let numbers = output((1...10).map(String.init).joined(separator: "\n"), in: timeline)
            XCTAssertTrue(numbers.waitForExistence(timeout: 5))
            XCTAssertTrue(toggle.isSelected)
            XCTAssertTrue(copy.isHittable)
            XCTAssertGreaterThanOrEqual(copy.frame.height, 44)
            XCTAssertLessThanOrEqual(toggle.frame.maxX, copy.frame.minX)
            capture(dark ? "Code dark" : "Code light")
            toggle.tap()
            XCTAssertTrue(numbers.waitForNonExistence(timeout: 5))
            app.terminate()
        }
    }

    func testPadMixedTimelineOpensAtLatestInPortrait() throws {
        try verifyMixedPortraitOpening(from: .portrait)
    }

    func testPadMixedTimelineOpensAfterRotatingToPortrait() throws {
        try verifyMixedPortraitOpening(from: .landscapeLeft)
    }

    private func verifyMixedPortraitOpening(from orientation: UIDeviceOrientation) throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .pad)
        let app = launch(personas: true, padOrientation: orientation, extraArguments: [
            "-ui-test-long-timeline", "-ui-test-large-timeline", "-ui-test-mixed-markdown"
        ])
        if orientation.isLandscape {
            XCTAssertGreaterThan(app.frame.width, app.frame.height)
            XCUIDevice.shared.orientation = .portrait
            // The mini collapses its sidebar when the portrait column becomes too narrow.
            app.openWorkspaceDrawerIfNeeded()
        }
        XCTAssertGreaterThan(app.frame.height, app.frame.width)
        openReadingConversation(in: app)
        let timeline = app.scrollViews["chat.timeline"]
        XCTAssertTrue(timeline.waitForExistence(timeout: 8))
        let last = output("第500轮回复", in: timeline)
        let visible = NSPredicate { _, _ in
            last.exists && !last.frame.isEmpty && timeline.frame.contains(last.frame)
        }
        wait(for: [XCTNSPredicateExpectation(predicate: visible, object: nil)], timeout: 8)
        capture(orientation.isLandscape ? "Rotated mixed reply" : "Portrait mixed reply")
        assertTimeline(timeline, endsAbove: app.buttons["composer.suggestReply"])
    }

    private func assertTimeline(_ timeline: XCUIElement, endsAbove control: XCUIElement,
                                file: StaticString = #filePath, line: UInt = #line) {
        // The last message may clear the composer even while history scrolls behind it.
        XCTAssertTrue(control.waitForExistence(timeout: 5), file: file, line: line)
        let separated = NSPredicate { _, _ in
            let viewport = timeline.frame
            let footer = control.frame
            return !viewport.isEmpty && !footer.isEmpty && viewport.maxY <= footer.minY + 1
        }
        let result = XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: separated, object: nil)], timeout: 4)
        XCTAssertEqual(result, .completed, "Timeline \(timeline.frame) overlaps composer control \(control.frame)",
                       file: file, line: line)
    }

    func testPadSuggestionsResizeTimelineWithoutCoveringLatestReply() throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .pad)
        let app = openLongTimeline(extra: ["-ui-test-large-timeline", "-ui-test-mixed-markdown"])
        let timeline = app.scrollViews["chat.timeline"]
        let last = output("第500轮回复", in: timeline)
        let toggle = app.buttons["composer.suggestReply"]
        let second = app.buttons["composer.replySuggestion.1"]
        XCTAssertTrue(last.waitForExistence(timeout: 8))
        assertTimeline(timeline, endsAbove: toggle)
        let originalHeight = timeline.frame.height

        toggle.tap()
        XCTAssertTrue(second.waitForExistence(timeout: 12))
        assertTimeline(timeline, endsAbove: toggle)
        XCTAssertTrue(second.isHittable)
        XCTAssertLessThan(timeline.frame.height, originalHeight)
        XCTAssertTrue(timeline.frame.contains(last.frame) && !last.frame.isEmpty)
        let actionsVisible = NSPredicate { _, _ in
            let viewport = timeline.frame
            let reply = last.frame
            return timeline.buttons.matching(identifier: "reply.followUp").allElementsBoundByIndex.contains {
                let frame = $0.frame
                return frame.minY >= reply.maxY && viewport.contains(frame) && $0.isHittable
            }
        }
        wait(for: [XCTNSPredicateExpectation(predicate: actionsVisible, object: nil)], timeout: 5)
        capture("Expanded suggestions")

        toggle.tap()
        XCTAssertTrue(second.waitForNonExistence(timeout: 5))
        assertTimeline(timeline, endsAbove: toggle)
        XCTAssertEqual(timeline.frame.height, originalHeight, accuracy: 1)
        XCTAssertTrue(timeline.frame.contains(last.frame) && !last.frame.isEmpty)

        timeline.swipeDown(velocity: .fast)
        let latest = app.buttons["chat.latest"]
        XCTAssertTrue(latest.waitForExistence(timeout: 5))
        toggle.tap()
        XCTAssertTrue(second.waitForExistence(timeout: 12))
        assertTimeline(timeline, endsAbove: toggle)
        XCTAssertTrue(latest.isHittable)
        XCTAssertFalse(last.exists && timeline.frame.contains(last.frame))
    }

    func testPadMixedTimelineReturnsToSamePositionWithReverseDrags() throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .pad)
        let app = openLongTimeline(extra: ["-ui-test-large-timeline", "-ui-test-mixed-markdown"])
        let timeline = app.scrollViews["chat.timeline"]
        let last = output("第500轮回复", in: timeline)
        let latest = app.buttons["chat.latest"]
        let atEnd = NSPredicate { _, _ in
            last.exists && !last.frame.isEmpty && timeline.frame.contains(last.frame) && !latest.exists
        }
        wait(for: [XCTNSPredicateExpectation(predicate: atEnd, object: nil)], timeout: 8)
        let initialGap = timeline.frame.maxY - last.frame.maxY
        let upper = timeline.coordinate(withNormalizedOffset: CGVector(dx: 0.45, dy: 0.2))
        let lower = timeline.coordinate(withNormalizedOffset: CGVector(dx: 0.45, dy: 0.8))
        for count in 1...3 {
            for _ in 0..<count {
                upper.press(forDuration: 0.1, thenDragTo: lower, withVelocity: .fast, thenHoldForDuration: 0.3)
            }
            XCTAssertTrue(latest.waitForExistence(timeout: 4))
            XCTAssertFalse(last.exists && timeline.frame.intersects(last.frame))
            // Reverse the gestures without tapping the button, which would recreate the scroll view.
            for _ in 0...count {
                lower.press(forDuration: 0.1, thenDragTo: upper, withVelocity: .fast, thenHoldForDuration: 0.3)
            }
            wait(for: [XCTNSPredicateExpectation(predicate: atEnd, object: nil)], timeout: 8)
            XCTAssertEqual(timeline.frame.maxY - last.frame.maxY, initialGap, accuracy: 2)
        }
    }

    func testPadMixedHistorySurvivesBackgroundAndReturnsToLatest() throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .pad)
        let app = openLongTimeline(extra: ["-ui-test-large-timeline", "-ui-test-mixed-markdown"])
        let timeline = app.scrollViews["chat.timeline"]
        let last = output("第500轮回复", in: timeline)
        let latest = app.buttons["chat.latest"]
        func expectTail() {
            let visible = NSPredicate { _, _ in
                last.exists && !last.frame.isEmpty && timeline.frame.contains(last.frame) && !latest.exists
            }
            wait(for: [XCTNSPredicateExpectation(predicate: visible, object: nil)], timeout: 8)
        }
        func roundTrip() {
            XCUIDevice.shared.press(.home)
            XCTAssertTrue(app.wait(for: .runningBackground, timeout: 8))
            app.activate()
            XCTAssertTrue(app.wait(for: .runningForeground, timeout: 8))
        }
        expectTail()
        let prompt = output("第499次现场记录", in: timeline)
        func revealPreviousPrompt() {
            for _ in 0..<12 {
                if prompt.exists && timeline.frame.contains(prompt.frame) && prompt.isHittable { break }
                let start = timeline.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.3))
                let end = timeline.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.65))
                start.press(forDuration: 0.1, thenDragTo: end, withVelocity: .fast, thenHoldForDuration: 0.3)
            }
            expectVisible(prompt)
            expectVisible(latest)
        }
        revealPreviousPrompt()
        capture("History before background")
        roundTrip()
        expectVisible(prompt)
        expectVisible(latest)
        capture("History after foreground")
        latest.tap()
        expectTail()
        roundTrip()
        expectTail()
        // Check that earlier rows remain reachable from the rebuilt bottom page.
        revealPreviousPrompt()
        latest.tap()
        expectTail()
        capture("Latest reply after a second return")
    }

    func testPadMixedMarkdownKeepsControlsAndPageBoundaryDuringFastScrolling() throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .pad)
        let app = openLongTimeline(extra: ["-ui-test-large-timeline", "-ui-test-mixed-markdown"])
        let timeline = app.scrollViews["chat.timeline"]
        let last = output("第500轮回复", in: timeline)
        let latest = app.buttons["chat.latest"]
        func expectLastReply() {
            let visible = NSPredicate { _, _ in
                last.exists && !last.frame.isEmpty && timeline.frame.contains(last.frame) && !latest.exists
            }
            wait(for: [XCTNSPredicateExpectation(predicate: visible, object: nil)], timeout: 8)
        }
        @discardableResult
        func reveal(_ matches: XCUIElementQuery) throws -> XCUIElement {
            for _ in 0..<10 {
                let frame = timeline.frame
                if let visible = matches.allElementsBoundByIndex.first(where: {
                    frame.contains($0.frame) && $0.isHittable
                }) { return visible }
                let start = timeline.coordinate(withNormalizedOffset: CGVector(dx: 0.45, dy: 0.27))
                let end = timeline.coordinate(withNormalizedOffset: CGVector(dx: 0.45, dy: 0.64))
                start.press(forDuration: 0.1, thenDragTo: end, withVelocity: .fast, thenHoldForDuration: 0.3)
            }
            return try XCTUnwrap(matches.allElementsBoundByIndex.first { $0.isHittable })
        }

        expectLastReply()
        let expand = try reveal(timeline.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "展开全部代码")))
        let collapse = timeline.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "收起代码")).firstMatch
        XCTAssertTrue(expand.label.contains("36"))
        expand.tap()
        XCTAssertTrue(collapse.waitForExistence(timeout: 6))
        if !collapse.isHittable { timeline.swipeUp(velocity: .slow) }
        collapse.tap()
        XCTAssertTrue(expand.waitForExistence(timeout: 6))
        let toggle = try reveal(timeline.buttons.matching(identifier: "显示行号"))
        let numbers = output((1...20).map(String.init).joined(separator: "\n"), in: timeline)
        XCTAssertFalse(toggle.isSelected)
        toggle.tap()
        XCTAssertTrue(numbers.waitForExistence(timeout: 5))
        XCTAssertTrue(toggle.isSelected)
        XCTAssertTrue(output("505.5", in: timeline).waitForExistence(timeout: 5))
        XCTAssertTrue(output("第499站", in: timeline).exists)
        capture("Mixed code and formula")
        assertTimeline(timeline, endsAbove: app.buttons["composer.suggestReply"])
        toggle.tap()
        XCTAssertTrue(numbers.waitForNonExistence(timeout: 5))
        XCTAssertFalse(toggle.isSelected)
        let copyButtons = timeline.buttons.matching(identifier: "复制表格")
        // Each fourth reply has the same copy button. Centre the actual station row so
        // a fast drag on the mini cannot silently measure turn 495 instead of 499.
        let station = output("第499站", in: timeline)
        let viewport = timeline.frame
        for _ in 0..<10 {
            let offset = viewport.midY - station.frame.midY
            if abs(offset) < viewport.height * 0.18 { break }
            let start = timeline.coordinate(withNormalizedOffset: CGVector(dx: 0.45, dy: offset > 0 ? 0.22 : 0.78))
            let limit = viewport.height * 0.52
            let end = start.withOffset(CGVector(dx: 0, dy: min(limit, max(-limit, offset))))
            start.press(forDuration: 0.1, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.3)
        }
        capture("Mixed table")
        assertTimeline(timeline, endsAbove: app.buttons["composer.suggestReply"])
        XCTAssertTrue(station.exists)
        XCTAssertTrue(!station.frame.isEmpty && viewport.contains(station.frame))
        // The last column is right aligned. It should reach the same edge as the copy control.
        let headers = timeline.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "距离"))
        let copy = try XCTUnwrap(copyButtons.allElementsBoundByIndex.first {
            !$0.frame.isEmpty && viewport.contains($0.frame) && $0.isHittable
        })
        let copyFrame = copy.frame
        let headerFrames = headers.allElementsBoundByIndex.map(\.frame)
        // iOS expands the accessibility frame of a header beyond the visible text.
        // Its center stays in the header row even when the top edge reaches into the toolbar.
        let distance = try XCTUnwrap(headerFrames.first {
            !$0.isEmpty && viewport.contains($0) && abs($0.midY - copyFrame.maxY - 16.5) < 3
        }, "Last column candidates \(headerFrames), copy control \(copyFrame)")
        XCTAssertEqual(distance.maxX, copyFrame.maxX, accuracy: 14)
        print("Table last header \(distance), copy control \(copyFrame)")
        let suggest = app.buttons["composer.suggestReply"]
        XCTAssertTrue(latest.isHittable)
        XCTAssertGreaterThanOrEqual(latest.frame.minY, viewport.maxY - 1)
        XCTAssertEqual(latest.frame.midY, suggest.frame.midY, accuracy: 2)
        XCTAssertGreaterThanOrEqual(latest.frame.minX, suggest.frame.maxX)

        let earlier = timeline.buttons["chat.earlierPage"]
        for _ in 0..<28 {
            if earlier.exists && earlier.isHittable { break }
            timeline.swipeDown(velocity: .fast)
        }
        expectVisible(earlier)
        earlier.tap()
        expectVisible(output("第471次现场记录", in: timeline))
        expectVisible(latest)
        latest.tap()
        expectLastReply()
    }

    func testPadHistoryFollowUpQuotesTheVisibleReplyAfterScrolling() throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .pad)
        let app = openLongTimeline(extra: ["-ui-test-large-timeline"])
        let timeline = app.scrollViews["chat.timeline"]
        let last = output("第500轮回复", in: timeline)
        XCTAssertTrue(last.waitForExistence(timeout: 8))
        XCTAssertTrue(timeline.frame.contains(last.frame) && !last.frame.isEmpty)
        let earlier = timeline.buttons["chat.earlierPage"]
        for _ in 0..<16 {
            if earlier.exists && earlier.isHittable { break }
            timeline.swipeDown(velocity: .fast)
        }
        expectVisible(earlier)
        // The first reply in the expanded 60-message window is turn 471. The
        // paragraph has a readable frame but does not itself need an activation point.
        let text = "第471轮回复：已记录溪水与石阶的变化。"
        let paragraph = output(text, in: timeline)
        XCTAssertTrue(paragraph.waitForExistence(timeout: 6))
        let viewport = timeline.frame
        let frame = paragraph.frame
        XCTAssertTrue(viewport.contains(frame) && !frame.isEmpty, paragraph.description)
        let buttons = timeline.buttons.matching(identifier: "reply.followUp").allElementsBoundByIndex
        let followUp = try XCTUnwrap(buttons.first {
            let bounds = $0.frame
            return viewport.contains(bounds) && bounds.minY >= frame.maxY &&
                bounds.minY - frame.maxY < 48 && $0.isHittable
        })
        followUp.tap()
        let quote = app.staticTexts["chatComposer.quote"]
        XCTAssertTrue(quote.waitForExistence(timeout: 6))
        XCTAssertTrue(quote.label.contains(text), quote.label)
        assertTimeline(timeline, endsAbove: quote)
    }

    func testOpeningPageFillsTallViewportWithEarlierCompactRows() throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .pad)
        let app = openLongTimeline(extra: ["-ui-test-compact-timeline"])
        let timeline = app.scrollViews["chat.timeline"]
        // The compact rows should fill the viewport while keeping the latest one visible.
        let earlier = timeline.staticTexts["短记录 74"]
        let last = timeline.staticTexts["短记录 80"]
        for row in [earlier, last] {
            expectVisible(row)
            XCTAssertTrue(timeline.frame.contains(row.frame))
        }
    }

    func testLongChatCanJumpOutsideTheLoadedPageAndReturnToLatest() throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .phone)
        let app = openLongTimeline(extra: ["-ui-test-large-timeline"])
        let timeline = app.scrollViews["chat.timeline"]
        let tail = output("第500轮回复", in: timeline)
        expectVisible(tail)
        app.buttons["更多操作"].tap()
        app.buttons["chat.questionDirectory"].tap()
        let firstQuestion = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "作者怎样写出雨后的变化")).firstMatch
        XCTAssertTrue(firstQuestion.waitForExistence(timeout: 5))
        firstQuestion.tap()
        expectVisible(output("作者怎样写出雨后的变化", in: timeline))
        let laterPage = timeline.buttons["chat.laterPage"]
        for _ in 0..<15 {
            if laterPage.exists && laterPage.isHittable { break }
            timeline.swipeUp(velocity: .fast)
        }
        expectVisible(laterPage)
        XCTAssertTrue(app.buttons["chat.latest"].isHittable)
        laterPage.tap()
        expectVisible(output("第30次现场记录", in: timeline))
        let earlierPage = timeline.buttons["chat.earlierPage"]
        if !earlierPage.isHittable { timeline.swipeDown(velocity: .slow) }
        expectVisible(earlierPage)
        earlierPage.tap()
        expectVisible(output("第29轮回复", in: timeline))
        app.buttons["chat.latest"].tap()
        expectVisible(tail)
    }

    func testLargeTimelineOpeningScrollingAndStreamingPerformance() throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .phone)
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-ui-test-workspaces", "-ui-test-personas", "-ui-test-long-timeline",
                               "-ui-test-large-timeline", "-ui-test-stream-output", "-AppleLanguages", "(zh-Hans)",
                               "-AppleLocale", "zh_CN"]
        let options = XCTMeasureOptions()
        options.iterationCount = 3
        options.invocationOptions = [.manuallyStart, .manuallyStop]
        var metrics: [XCTMetric] = [XCTClockMetric(), XCTCPUMetric(application: app)]
        #if compiler(>=6.2)
        if #available(iOS 26, *) { metrics.append(XCTHitchMetric(application: app)) }
        #endif
        measure(metrics: metrics, options: options) {
            app.launch()
            app.openWorkspaceDrawerIfNeeded()
            let chat = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "山路手记")).firstMatch
            XCTAssertTrue(chat.waitForExistence(timeout: 10))
            let timeline = app.scrollViews["chat.timeline"]
            startMeasuring()
            chat.tap()
            expectVisible(output("第500轮回复", in: timeline))
            app.buttons["fixture.advanceOutput"].tap()
            let tail = output("Batch 1, observation 8.", in: timeline)
            expectVisible(tail)
            scrollToHistory(in: timeline, awayFrom: tail)
            app.buttons["chat.latest"].tap()
            expectVisible(tail)
            stopMeasuring()
            app.terminate()
        }
    }

    func testWidePhoneReadingCanRevealHistoryAndDockPanels() throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .phone)
        let app = launch(personas: true, sourceLayout: true, extraArguments: ["-ui-test-reading-code-preview"])
        let window = app.windows.firstMatch
        try XCTSkipUnless(window.horizontalSizeClass == .regular && window.frame.width >= 800)
        openReadingConversation(in: app)

        let history = app.descendants(matching: .any).matching(identifier: "chat.history.list").firstMatch
        let toggle = app.buttons["chat.history"]
        let location = app.staticTexts["reading.location"]
        XCTAssertTrue(location.waitForExistence(timeout: 5))
        XCTAssertFalse(history.isHittable)
        toggle.tap()
        XCTAssertTrue(history.waitForExistence(timeout: 5), app.debugDescription)
        app.buttons["workspace.history.close"].tap()
        XCTAssertTrue(history.waitForNonExistence(timeout: 5))

        app.buttons["chat.inspector"].tap()
        let inspector = app.descendants(matching: .any).matching(identifier: "chat.inspectorPanel").firstMatch
        XCTAssertTrue(inspector.waitForExistence(timeout: 5))
        inspector.buttons["关闭"].tap()
        XCTAssertTrue(location.wait(for: \.isHittable, toEqual: true, timeout: 5))

        app.buttons["预览"].firstMatch.tap()
        let close = app.buttons["artifact.docked.close"]
        XCTAssertTrue(close.wait(for: \.isHittable, toEqual: true, timeout: 5))
        XCTAssertFalse(app.buttons["artifact.docked.popOut"].exists)
        close.tap()
        XCTAssertTrue(location.wait(for: \.isHittable, toEqual: true, timeout: 5))

        toggle.tap()
        history.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "访谈笔记对比")).firstMatch.tap()
        XCTAssertTrue(history.waitForExistence(timeout: 5))
        app.buttons["chat.inspector"].tap()
        XCTAssertTrue(inspector.waitForExistence(timeout: 5))
        XCTAssertTrue(history.waitForNonExistence(timeout: 5))
        inspector.buttons["关闭"].tap()
        XCTAssertTrue(history.waitForExistence(timeout: 5))
    }

    func testDuoFoldingKeepsStreamingHistoryReadingAndFocusedDraft() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["FUGUE_TEST_DUO_POSES"] == "1")
        let app = openLongTimeline(extra: ["-ui-test-stream-output", "-ui-test-long-reading-chapter"])
        let window = app.windows.firstMatch
        let timeline = app.scrollViews["chat.timeline"]
        let input = app.descendants(matching: .any).matching(identifier: "chatComposer.input").firstMatch
        let advance = app.buttons["fixture.advanceOutput"]
        let chapter = app.staticTexts["reading.location"]
        func awaitPose(_ sizeClass: XCUIElement.SizeClass, _ step: String) {
            print("Duo reading awaiting " + step)
            XCTAssertTrue(window.wait(for: \.horizontalSizeClass, toEqual: sizeClass, timeout: 90), step)
        }
        func typeWithoutRefocusing(_ text: String, expecting draft: String) {
            // XCTest can deliver the key even after a 60s animation timeout.
            let start = ContinuousClock.now
            input.typeText(text)
            XCTAssertLessThan(start.duration(to: .now), .seconds(60), "Post-fold input stalled waiting for animations")
            XCTAssertEqual(input.value as? String, draft)
        }
        func checkDraft() {
            XCTAssertEqual(input.value as? String, "7194")
            let keyboard = app.keyboards.firstMatch
            // A size-class change can precede the keyboard moving to the
            // active display. A keyboard below the window also exists in AX.
            waitForSettledKeyboard(in: app, nextTo: input)
            XCTAssertTrue(keyboard.keys["q"].wait(for: \.isHittable, toEqual: true, timeout: 5))
            XCTAssertTrue(window.frame.intersects(keyboard.frame))
            print("Duo composer \(input.frame) and keyboard \(keyboard.frame)")
            XCTAssertLessThanOrEqual(input.frame.maxY, keyboard.frame.minY, "The input must stay visible above the keyboard")
            // Having returned to the latest reply, changing screens with a focused
            // composer must not take us back to an unrelated historical turn.
            expectVisible(output("Batch 2, observation 8.", in: timeline))
        }

        awaitPose(.regular, "initial open")
        app.buttons["reading.nextChapter"].tap()
        XCTAssertTrue(chapter.label.contains("溪边的旧路"))
        let reader = app.scrollViews["reading.text"]
        XCTAssertTrue(reader.waitForExistence(timeout: 5))
        reader.swipeUp(velocity: .slow)
        reader.swipeUp(velocity: .slow)
        let place = try XCTUnwrap(chapter.value as? String)
        XCTAssertTrue(place.contains(where: { $0.isNumber }))
        XCTAssertNotEqual(place, "第 1 段")
        advance.tap()
        expectVisible(output("Batch 1, observation 8.", in: timeline))
        scrollToHistory(in: timeline, awayFrom: output("Batch 1, observation 8.", in: timeline))
        let prompts = timeline.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@ AND label ENDSWITH %@", "第", "次现场记录"))
        let visiblePrompts = prompts.allElementsBoundByIndex.filter { $0.isHittable }.map(\.label)
        XCTAssertFalse(visiblePrompts.isEmpty)
        awaitPose(.compact, "closed on history")
        XCTAssertTrue(app.buttons["reading.open"].isHittable)
        XCTAssertTrue(visiblePrompts.contains { timeline.staticTexts[$0].isHittable })
        XCTAssertEqual(advance.label, "Advance fixture output: 1")
        advance.tap()
        XCTAssertTrue(visiblePrompts.contains { timeline.staticTexts[$0].isHittable })
        app.buttons["chat.latest"].tap()
        let nextBatch = output("Batch 2, observation", in: timeline)
        XCTAssertTrue(nextBatch.waitForExistence(timeout: 5))
        XCTAssertEqual(advance.label, "Advance fixture output: 2")
        app.buttons["reading.open"].tap()
        XCTAssertTrue(chapter.waitForExistence(timeout: 5))
        XCTAssertTrue(chapter.label.contains("溪边的旧路"))
        func checkPlace() {
            let restored = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", place), object: chapter)
            XCTAssertEqual(XCTWaiter.wait(for: [restored], timeout: 5), .completed, "Expected \(place), found \(String(describing: chapter.value))")
        }
        checkPlace()
        app.buttons["完成"].firstMatch.tap()
        input.tap()
        input.typeText("7194")
        checkDraft()
        awaitPose(.regular, "reopened with keyboard")
        checkDraft()
        XCTAssertTrue(chapter.label.contains("溪边的旧路"))
        checkPlace()
        // AX queries alone don't synchronize input with the new display.
        // Exercise the focused composer before switching displays again.
        typeWithoutRefocusing("6", expecting: "71946")
        typeWithoutRefocusing(XCUIKeyboardKey.delete.rawValue, expecting: "7194")
        awaitPose(.compact, "refolded with keyboard")
        checkDraft()
        typeWithoutRefocusing("2", expecting: "71942")
    }

    func testStreamingReplyFollowsUntilReadingHistoryAndResumesAtLatest() throws {
        try verifyChangingTimeline(transcript: false)
    }

    func testLiveCallMuteTypingImmersiveAndReview() {
        let app = openLongTimeline(extra: ["-ui-test-transcript-output", "-ui-test-live-controls"])
        let start = app.buttons["fixture.simulateCall"]
        expectVisible(start)
        start.tap()
        let takeTurn = app.buttons["practice.takeTurn"]
        expectVisible(takeTurn)
        XCTAssertTrue(takeTurn.isEnabled)
        app.buttons["静音"].firstMatch.tap()
        XCTAssertTrue(takeTurn.wait(for: \.isEnabled, toEqual: false, timeout: 3))
        let options = app.buttons["chatLive.options"]
        expectVisible(options)
        options.tap()
        app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "沉浸通话")).firstMatch.tap()
        XCTAssertTrue(app.scrollViews["liveVoice.focus"].waitForExistence(timeout: 5))
        capture("Immersive voice call")
        let typeButton = app.buttons["liveVoice.type"]
        typeButton.tap()
        let send = app.buttons["发送文字"]
        XCTAssertTrue(send.waitForExistence(timeout: 5))
        let draft = app.descendants(matching: .any)["liveVoice.draft"].firstMatch
        tapAfterKeyboardLayout(typeButton, beside: draft, in: app)
        XCTAssertTrue(send.waitForNonExistence(timeout: 5))
        options.tap()
        app.buttons["挂断并总结"].firstMatch.tap()
        XCTAssertTrue(app.navigationBars["通话总结"].waitForExistence(timeout: 8))
        capture("On-device call review")
    }

    func testLiveTranscriptFollowsUntilReadingHistoryAndResumesAtLatest() throws {
        try verifyChangingTimeline(transcript: true)
    }

    private func openLongTimeline(extra: [String] = []) -> XCUIApplication {
        continueAfterFailure = false
        let app = launch(personas: true, extraArguments: ["-ui-test-long-timeline"] + extra)
        openReadingConversation(in: app)
        return app
    }

    private func openReadingConversation(in app: XCUIApplication) {
        let list = app.collectionViews["chat.history.list"]
        let hasList = UIDevice.current.userInterfaceIdiom == .pad || list.exists
        let buttons = hasList ? list.buttons : app.buttons
        let chat = buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "山路手记")).firstMatch
        if hasList {
            XCTAssertTrue(list.waitForExistence(timeout: 8))
            for _ in 0..<4 {
                if chat.isHittable { break }
                list.swipeUp()
            }
        }
        expectVisible(chat)
        chat.tap()
    }

    private func output(_ text: String, in timeline: XCUIElement) -> XCUIElement {
        timeline.descendants(matching: .any).matching(
            NSPredicate(format: "label CONTAINS %@ OR value CONTAINS %@", text, text)
        ).firstMatch
    }

    private func expectVisible(_ element: XCUIElement, file: StaticString = #filePath, line: UInt = #line) {
        // Each accessibility query can require another snapshot of the whole split view.
        // Wait on a single property, then check the settled frame outside the polling loop.
        let isPad = UIDevice.current.userInterfaceIdiom == .pad
        XCTAssertTrue(element.wait(for: \.isHittable, toEqual: true, timeout: isPad ? 8 : 6),
                      element.description, file: file, line: line)
        if isPad {
            let frame = element.frame
            XCTAssertTrue(!frame.isEmpty && frame.minX.isFinite && frame.minY.isFinite,
                          "Invalid element frame: \\(frame)", file: file, line: line)
        }
    }

    private func scrollToHistory(in timeline: XCUIElement, awayFrom last: XCUIElement) {
        for _ in 0..<4 where last.isHittable { timeline.swipeDown(velocity: .slow) }
        XCTAssertFalse(last.isHittable, "The last output must actually leave the viewport")
    }

    private func verifyChangingTimeline(transcript: Bool) throws {
        let app = openLongTimeline(extra: [transcript ? "-ui-test-transcript-output" : "-ui-test-stream-output"])
        let timeline = app.scrollViews["chat.timeline"]
        let advance = app.buttons["fixture.advanceOutput"]
        let latest = app.buttons["chat.latest"]
        func tail(_ batch: Int) -> XCUIElement { output("Batch \(batch), observation 8.", in: timeline) }
        func expectTail(_ batch: Int) {
            let element = tail(batch)
            expectVisible(element)
            // A multiline transcript can remain hittable with its newest line below the viewport.
            XCTAssertLessThanOrEqual(element.frame.maxY, timeline.frame.maxY + 1)
        }

        advance.tap()
        expectTail(1)
        scrollToHistory(in: timeline, awayFrom: tail(1))
        let prompts = timeline.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@ AND label ENDSWITH %@", "第", "次现场记录"))
        // Lazy rows can be present in the accessibility tree far outside the viewport.
        // Only ask XCTest for an activation point on a fully visible prompt.
        let viewport = timeline.frame
        let anchor = try XCTUnwrap(prompts.allElementsBoundByIndex.first { element in
            let frame = element.frame
            return !frame.isEmpty && viewport.contains(frame) && element.isHittable
        })
        let label = anchor.label
        let y = anchor.frame.midY
        advance.tap()
        XCTAssertTrue(advance.label.contains("2"))
        XCTAssertTrue(latest.isHittable)
        XCTAssertFalse(tail(2).isHittable)
        let samePrompt = timeline.staticTexts[label]
        XCTAssertTrue(timeline.frame.contains(samePrompt.frame))
        XCTAssertTrue(samePrompt.isHittable)
        XCTAssertEqual(samePrompt.frame.midY, y, accuracy: 4, "New output should leave the historical message in place")

        latest.tap()
        expectTail(2)
        advance.tap()
        expectTail(3)
        XCTAssertFalse(latest.exists)
    }

    private func verifyModelPosition(_ model: XCUIElement, in app: XCUIApplication, tabletTopFraction: CGFloat) {
        XCTAssertEqual(app.buttons.matching(identifier: "chatComposer.model").count, 1)
        if UIDevice.current.userInterfaceIdiom == .phone {
            let input = app.descendants(matching: .any).matching(identifier: "chatComposer.input").firstMatch
            XCTAssertGreaterThan(model.frame.midY, app.frame.height * 0.5)
            XCTAssertLessThanOrEqual(model.frame.maxY, input.frame.minY + 1)
        } else {
            XCTAssertLessThan(model.frame.midY, app.frame.height * tabletTopFraction)
        }
    }

    func testPhoneFollowUpQuotesAnswerAndKeepsDraftWhenChangingModel() throws {
        let app = try openPhoneReply()
        let followUp = app.buttons["reply.followUp"]
        XCTAssertTrue(followUp.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertFalse(app.buttons["reply.regenerate"].exists)
        app.buttons["reply.more"].tap()
        app.buttons["reply.manage"].tap()
        let regenerate = app.buttons["重答"]
        XCTAssertTrue(regenerate.waitForExistence(timeout: 4), app.debugDescription)
        regenerate.tap()
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "原模型重答")).firstMatch.waitForExistence(timeout: 4), app.debugDescription)
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.04, dy: 0.15)).tap()
        capture("Reply actions and model above input")
        followUp.tap()
        let quote = app.staticTexts["chatComposer.quote"]
        XCTAssertTrue(quote.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertTrue(quote.label.contains("山路手记 · 溪边的旧路"), quote.label)
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
        let input = app.textFields["chatComposer.input"]
        input.typeText("draft")
        let model = app.buttons["chatComposer.model"]
        tapAfterKeyboardLayout(model, beside: input, in: app)
        app.buttons["modelPicker.select.sample-b"].firstMatch.tap()
        XCTAssertTrue(model.label.contains("sample-b"), model.label)
        XCTAssertEqual(input.value as? String, "draft")
        XCTAssertTrue(quote.exists)
        app.buttons["移除引用"].tap()
        XCTAssertFalse(quote.exists)
        XCTAssertEqual(input.value as? String, "draft")
    }

    private func openPhoneReply() throws -> XCUIApplication {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .phone)
        let app = launch(personas: true)
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "山路手记")).firstMatch.tap()
        return app
    }

    private func selectWords(in paragraph: XCUIElement) throws -> String {
        XCTAssertTrue(paragraph.waitForExistence(timeout: 5))
        let body = try XCTUnwrap(paragraph.value as? String)
        paragraph.coordinate(withNormalizedOffset: CGVector(dx: 0.28, dy: 0.18)).press(forDuration: 1)
        return body
    }

    private func verifySelectedQuote(in app: XCUIApplication, from body: String) {
        let quote = app.staticTexts["chatComposer.quote"]
        XCTAssertTrue(quote.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertFalse(quote.label.isEmpty)
        XCTAssertNotEqual(quote.label, body)
        XCTAssertTrue(body.contains(quote.label), quote.label)
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
    }

    func testPhoneFollowUpQuotesOnlySelectedText() throws {
        let app = try openPhoneReply()
        let body = try selectWords(in: app.textViews.matching(identifier: "reply.paragraph").firstMatch)
        let action = app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "追问")).firstMatch
        XCTAssertTrue(action.waitForExistence(timeout: 5), app.debugDescription)
        action.tap()
        verifySelectedQuote(in: app, from: body)
        capture("Follow up on selected words")
    }

    func testReplyMenuReflectsBookmarkChangesWhenReopened() {
        let app = launch()
        let chat = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "山路手记")).firstMatch
        XCTAssertTrue(chat.waitForExistence(timeout: 8))
        chat.tap()
        let more = app.buttons["reply.more"]
        XCTAssertTrue(more.waitForExistence(timeout: 6))
        XCTAssertEqual(more.label, "更多消息操作")
        for title in ["收藏消息", "取消收藏"] {
            XCTAssertEqual(app.buttons["reply.bookmark"].label, title)
            more.tap()
            app.buttons["reply.organize"].tap()
            let bookmark = app.buttons.matching(NSPredicate(format: "label == %@ AND identifier != %@", title, "reply.bookmark")).firstMatch
            XCTAssertTrue(bookmark.waitForExistence(timeout: 5))
            if title == "取消收藏" { capture("Reply actions after bookmarking") }
            bookmark.tap()
            XCTAssertTrue(bookmark.waitForNonExistence(timeout: 5))
        }
        more.tap()
        app.buttons["reply.organize"].tap()
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label == %@ AND identifier != %@", "收藏消息", "reply.bookmark")).firstMatch.waitForExistence(timeout: 5))
    }

    func testReplyTranslationOpensEditableTextAndWaitsForUserAction() {
        let app = launch(personas: true)
        openReadingConversation(in: app)
        let more = app.buttons["reply.more"].firstMatch
        XCTAssertTrue(more.waitForExistence(timeout: 6))
        more.tap()
        app.buttons["reply.process"].tap()
        for title in ["摘要", "改写", "翻译", "提取标签"] {
            XCTAssertTrue(app.buttons[title].waitForExistence(timeout: 5), title)
        }
        app.buttons["翻译"].tap()
        let input = app.descendants(matching: .any)["modelWorkshop.input"].firstMatch
        XCTAssertTrue(input.waitForExistence(timeout: 6), app.debugDescription)
        let text = input.value as? String ?? ""
        XCTAssertTrue(text.contains("倒伏的草"))
        XCTAssertFalse(text.contains("作者怎样写出雨后的变化"))
        XCTAssertEqual(app.buttons["modelWorkshop.run"].label, "打开系统翻译")
        XCTAssertFalse(app.textViews["modelWorkshop.revisionResult"].exists)
        app.navigationBars["翻译"].buttons["关闭"].tap()
        XCTAssertTrue(more.waitForExistence(timeout: 5))
    }

    func testReplyDetailsAndPDFLiveInMoreMenu() throws {
        let app = try openPhoneReply()
        let more = app.buttons["reply.more"]
        XCTAssertTrue(more.waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["reply.details"].exists)
        let bookmark = app.buttons["reply.bookmark"]
        XCTAssertTrue(bookmark.isHittable)
        XCTAssertEqual(bookmark.label, "收藏消息")
        bookmark.tap()
        XCTAssertTrue(bookmark.wait(for: \.label, toEqual: "取消收藏", timeout: 4))
        bookmark.tap()
        XCTAssertTrue(bookmark.wait(for: \.label, toEqual: "收藏消息", timeout: 4))
        more.tap()
        for id in ["reply.process", "reply.organize", "reply.manage", "reply.share"] {
            XCTAssertTrue(app.buttons[id].waitForExistence(timeout: 5), id)
        }
        capture("Reply menu groups")
        app.buttons["reply.share"].tap()
        XCTAssertTrue(app.buttons["导出 PDF 文档"].exists)
        XCTAssertFalse(app.buttons["导出分享长图"].exists)
        app.buttons["预览分享图片"].tap()
        XCTAssertTrue(app.images["reply.image.preview"].waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertTrue(app.buttons["reply.image.share"].isEnabled)
        capture("Reply image preview")
        app.navigationBars["预览分享图片"].buttons["关闭"].tap()
        more.tap()
        app.buttons["reply.manage"].tap()
        app.buttons["回复详情"].tap()
        let model = app.descendants(matching: .any)["reply.details.model"]
        XCTAssertTrue(model.waitForExistence(timeout: 5), app.debugDescription)
        let close = app.buttons["reply.details.close"]
        if !close.isHittable { app.swipeUp() }
        XCTAssertGreaterThanOrEqual(close.frame.width, 44)
        XCTAssertGreaterThanOrEqual(close.frame.height, 44)
        close.tap()
        XCTAssertFalse(model.exists)
        XCTAssertTrue(more.waitForExistence(timeout: 5))
    }

    func testPhoneReplyFooterUsesActiveSelection() throws {
        let app = try openPhoneReply()
        let body = try selectWords(in: app.textViews.matching(identifier: "reply.paragraph").firstMatch)
        app.buttons["reply.followUp"].tap()
        verifySelectedQuote(in: app, from: body)
    }

    func testPhoneCanQuoteSelectionFromFullReplySheet() throws {
        let app = try openPhoneReply()
        app.buttons["reply.more"].tap()
        app.buttons["reply.process"].tap()
        app.buttons["选择文本"].tap()
        let quoteSelection = app.buttons["reply.quoteSelection"]
        XCTAssertTrue(quoteSelection.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertFalse(quoteSelection.isEnabled)
        let text = app.textViews["reply.selectText"]
        let body = try XCTUnwrap(text.value as? String)
        text.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.08)).press(forDuration: 1)
        XCTAssertTrue(quoteSelection.isEnabled)
        quoteSelection.tap()
        verifySelectedQuote(in: app, from: body)
    }

    func testPhoneHistoricalComparisonAllowsQuoteAndBookmarkWithoutRegeneration() throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .phone)
        let app = launch(personas: true)
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "访谈笔记")).firstMatch.tap()
        let more = app.buttons.matching(identifier: "reply.more").firstMatch
        XCTAssertTrue(more.waitForExistence(timeout: 6))
        XCTAssertTrue(app.staticTexts.matching(identifier: "chat.comparisonSelected").firstMatch.exists)
        XCTAssertTrue(app.buttons.matching(identifier: "reply.followUp").firstMatch.isHittable)
        // The composer can select a model for a new turn, never to rewrite an archived candidate.
        XCTAssertTrue(app.buttons["chatComposer.model"].isHittable)
        XCTAssertFalse(app.buttons["reply.regenerate"].exists)
        XCTAssertTrue(app.buttons["reply.bookmark"].firstMatch.isHittable)
        more.tap()
        app.buttons["reply.organize"].tap()
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label == %@ AND identifier != %@", "收藏消息", "reply.bookmark")).firstMatch.waitForExistence(timeout: 6), app.debugDescription)
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.04, dy: 0.15)).tap()
        more.tap()
        app.buttons["reply.manage"].tap()
        XCTAssertTrue(app.buttons["回复详情"].exists)
        XCTAssertFalse(app.buttons["reply.regenerate"].exists)
        XCTAssertFalse(app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "重答")).firstMatch.exists)
    }

    func testBookFriendKeepsSeparateProgressAndModelControls() {
        let app = launch(sourceLayout: true)
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "旅人私聊")).firstMatch.tap()
        let progress = app.buttons["bookChat.progress"]
        XCTAssertTrue(progress.waitForExistence(timeout: 8))
        let model = app.buttons["chatComposer.model"]
        XCTAssertTrue(model.isHittable)
        verifyModelPosition(model, in: app, tabletTopFraction: 0.35)
        XCTAssertFalse(app.buttons["composer.knowledge"].exists)
        let open = app.buttons["reading.open"]
        if open.exists { open.tap() }
        let chapterProgress = app.staticTexts["reading.progress"]
        XCTAssertTrue(chapterProgress.waitForExistence(timeout: 6), app.debugDescription)
        XCTAssertFalse(app.buttons["reading.nextChapter"].exists)
        XCTAssertFalse(app.staticTexts["溪边的旧路"].exists)
        let done = app.navigationBars["原文"].buttons["完成"]
        if done.exists { done.tap() }
        progress.tap()
        XCTAssertTrue(app.navigationBars["阅读进度"].waitForExistence(timeout: 5))
    }

    func testReplyActionsRemainUsableAtLargeType() {
        let app = launch(extraArguments: ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityL",
                                          "-iosbox.pref.fontScale", "1.18"])
        let history = app.collectionViews["chat.history.list"]
        let chat = history.staticTexts["山路手记"]
        for _ in 0..<6 where !chat.isHittable { history.swipeUp() }
        XCTAssertTrue(chat.isHittable, app.debugDescription)
        chat.tap()
        let more = app.buttons["reply.more"]
        XCTAssertTrue(more.waitForExistence(timeout: 8), app.debugDescription)
        let input = app.descendants(matching: .any).matching(identifier: "chatComposer.input").firstMatch
        XCTAssertTrue(input.waitForExistence(timeout: 8), app.debugDescription)
        let composerTop = UIDevice.current.userInterfaceIdiom == .phone ? app.buttons["chatComposer.model"] : input
        for _ in 0..<3 where !more.isHittable || more.frame.maxY > composerTop.frame.minY {
            app.swipeUp()
        }
        XCTAssertLessThanOrEqual(more.frame.maxY, composerTop.frame.minY, app.debugDescription)
        for id in ["reply.copy", "reply.followUp", "reply.bookmark", "reply.more"] {
            let item = app.buttons[id]
            XCTAssertTrue(item.isHittable, id)
            XCTAssertGreaterThanOrEqual(item.frame.width, 44, id)
            XCTAssertGreaterThanOrEqual(item.frame.height, 44, id)
        }
        XCTAssertFalse(app.buttons["朗读回复"].exists)
        capture("Reply actions with large text")
        more.tap()
        app.buttons["reply.process"].tap()
        for title in ["朗读回复", "选择文本", "摘要", "改写", "翻译"] {
            XCTAssertTrue(app.buttons[title].waitForExistence(timeout: 4), title)
        }
        app.buttons["选择文本"].tap()
        XCTAssertTrue(app.textViews["reply.selectText"].waitForExistence(timeout: 5))
        app.navigationBars.buttons["完成"].firstMatch.tap()
        more.tap()
        app.buttons["reply.share"].tap()
        XCTAssertTrue(app.buttons["复制 Markdown 原文"].waitForExistence(timeout: 4))
    }

    func testLargeTextKeepsConversationTitlesSeparateFromBadges() {
        let app = launch(extraArguments: ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityL"])
        let history = app.collectionViews["chat.history.list"]
        let row = history.cells.containing(.staticText, identifier: "访谈笔记对比").firstMatch
        let title = row.staticTexts["访谈笔记对比"]
        let badge = row.staticTexts["对比"]
        for _ in 0..<4 where !title.exists || !title.isHittable {
            history.swipeUp()
        }
        XCTAssertTrue(title.waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertFalse(badge.exists)
        XCTAssertGreaterThan(title.frame.width, row.frame.width * 0.35)
        capture("Conversation titles at large text")
    }

    func testNewTopicKeepsDraftAndEarlierMessages() {
        let app = launch()
        app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "山路手记")).firstMatch.tap()
        let input = app.descendants(matching: .any).matching(identifier: "chatComposer.input").firstMatch
        XCTAssertTrue(input.waitForExistence(timeout: 8), app.debugDescription)
        let timeline = app.scrollViews["chat.timeline"]
        let question = timeline.staticTexts["作者怎样写出雨后的变化？"]
        XCTAssertTrue(question.waitForExistence(timeout: 5))
        input.tap()
        input.typeText("保留这份草稿")
        app.buttons["添加附件与能力"].tap()
        XCTAssertTrue(app.staticTexts["添加内容"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["对话与发送设置"].exists)
        let settings = app.scrollViews["composer.tools.settings"]
        let newTopic = app.buttons["开始新话题"]
        for _ in 0..<4 where !newTopic.isHittable { settings.swipeLeft() }
        XCTAssertTrue(newTopic.isHittable, app.debugDescription)
        newTopic.tap()
        let divider = timeline.staticTexts["已清除上文，以下开启新话题"]
        XCTAssertTrue(divider.waitForExistence(timeout: 5))
        XCTAssertEqual(input.value as? String, "保留这份草稿")
        // The keyboard can leave only the divider and the last lines of the reply
        // visible in landscape. Read back the earlier question from this same chat.
        for _ in 0..<3 {
            if question.exists && timeline.frame.contains(question.frame) { break }
            timeline.swipeDown(velocity: .slow)
        }
        XCTAssertTrue(question.exists)
        expectVisible(question)
        XCTAssertTrue(timeline.frame.contains(question.frame))
        XCTAssertEqual(input.value as? String, "保留这份草稿")
    }

    func testDirectoryShowsPeopleAndBookFriendsAndKeepsShelfSeparate() {
        // Other flows finish onboarding. This flow needs a first-time learner on every run.
        let app = launch(personas: true, sourceLayout: true, extraArguments: [
            "-ui-test-learning-journal", "-iosbox.pref.moduleGroupChatEnabled", "YES",
            "-iosbox.pref.moduleEnglishCoachEnabled", "YES"
        ])
        app.openWorkspaceDrawerIfNeeded()
        app.openWorkspaceLibrary()
        app.selectWorkshopSection("好友")
        XCTAssertTrue(app.buttons["林舟"].waitForExistence(timeout: 8), app.debugDescription)
        let bookFriend = app.buttons.matching(NSPredicate(format: "label CONTAINS %@ AND label CONTAINS %@", "旅人", "山路手记")).firstMatch
        XCTAssertTrue(bookFriend.exists, app.debugDescription)
        capture("People and book friends together")
        app.selectWorkshopSection("书架")
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "开始阅读《")).firstMatch.waitForExistence(timeout: 6))
        XCTAssertFalse(app.buttons["林舟"].exists)
        app.selectWorkshopSection("学习")
        XCTAssertTrue(app.staticTexts["定制你的无课本 AI 语习私教"].waitForExistence(timeout: 5), app.debugDescription)
    }

    private func openUsage(in app: XCUIApplication) {
        app.openWorkspaceSettings()
        tapUsageLedger(in: app)
    }

    private func tapUsageLedger(in app: XCUIApplication) {
        let usage = app.buttons["用量与费用账本"]
        let list = app.collectionViews["settings.providerList"]
        for _ in 0..<6 where !usage.isHittable && list.exists { list.swipeUp() }
        XCTAssertTrue(usage.isHittable, app.debugDescription)
        usage.tap()
    }

    func testUnpricedRequestShowsItsCountAndPricingState() {
        let app = launch(extraArguments: ["-ui-test-unpriced-usage"])
        openUsage(in: app)
        XCTAssertTrue(app.staticTexts["未定价"].firstMatch.waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertTrue(app.staticTexts["完整 1"].exists)
        XCTAssertFalse(app.staticTexts["usage.empty"].exists)
    }

    func testMixedPricingKeepsUnpricedRequestsVisibleBesideTheEstimate() {
        let app = launch(extraArguments: ["-ui-test-unpriced-usage", "-ui-test-mixed-pricing",
                                          "-iosbox.pref.monthlyBudgetLimit", "1.2", "-iosbox.pref.monthlyBudgetCurrency", "USD",
                                          "-iosbox.pref.monthlyBudgetAlertRatio", "0.8"])
        openUsage(in: app)
        XCTAssertTrue(app.staticTexts["另有 1 次未定价"].waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertTrue(app.staticTexts["完整 2"].exists)
        let warning = app.buttons["usage.budgetWarning"]
        XCTAssertTrue(warning.label.contains("已接近本月预算上限"), app.debugDescription)
        capture("Mixed pricing and monthly budget warning")
    }

    func testPadSidebarShowsCommittedMonthlySpend() throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .pad)
        let app = launch(personas: true, extraArguments: ["-ui-test-unpriced-usage", "-ui-test-mixed-pricing", "-iosbox.pref.moduleUsageTabEnabled", "YES", "-iosbox.pref.simpleDailyMode", "NO"])
        let sidebar = app.descendants(matching: .any).matching(identifier: "workspace.bottomDock").firstMatch
        let usage = sidebar.buttons["用量"]
        XCTAssertTrue(usage.waitForExistence(timeout: 10), app.debugDescription)
        let amount = NSPredicate(format: "value CONTAINS %@", "USD 1")
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: amount, object: usage)], timeout: 10), .completed)
    }

    func testUsageSummaryPrecedesFiltersAndDistinguishesAnEmptyMonth() {
        let app = launch()
        openUsage(in: app)
        let empty = app.staticTexts["usage.empty"]
        XCTAssertTrue(empty.waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertEqual(empty.label, "本月还没有请求")
        let filters = app.buttons["usage.filters"]
        XCTAssertLessThan(app.staticTexts["请求次数"].firstMatch.frame.midY, filters.frame.midY)
        let ledger = app.collectionViews.containing(.staticText, identifier: "usage.empty")
        let providerFilter = ledger.staticTexts["服务商"]
        XCTAssertFalse(providerFilter.exists)
        capture("Usage summary before filters")
        filters.tap()
        XCTAssertTrue(providerFilter.waitForExistence(timeout: 5), app.debugDescription)
        app.buttons["上个月"].tap()
        XCTAssertEqual(empty.label, "该月没有请求")
        app.buttons["下个月"].tap()
        XCTAssertEqual(empty.label, "本月还没有请求")
        app.buttons["usage.budget"].tap()
        XCTAssertTrue(app.navigationBars["设置月度预算"].waitForExistence(timeout: 5))
    }

    func testGroupKnowledgeMenuListsAllBoundBooksInTheToolbar() {
        let app = launch(sourceLayout: true)
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "读书小组")).firstMatch.tap()
        let sources = app.buttons["composer.knowledge"]
        XCTAssertTrue(sources.waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertLessThan(sources.frame.midY, app.frame.height * 0.25)
        XCTAssertTrue(sources.label.contains("山路手记") && sources.label.contains("走访笔记"), sources.label)
        XCTAssertFalse(app.buttons["chatComposer.model"].exists)
        sources.tap()
        let skip = app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "本次不使用知识库")).firstMatch
        XCTAssertTrue(skip.waitForExistence(timeout: 5))
        skip.tap()
        XCTAssertTrue(sources.label.contains("已关闭"))
    }

    func testSettingsListConfiguredModelsAndDirectoryOpensPrivatePersona() throws {
        let app = launch(personas: true, extraArguments: ["-iosbox.pref.moduleGroupChatEnabled", "YES"])
        app.openWorkspaceSettings()
        app.buttons["新对话默认设置"].tap()
        let model = app.buttons["newChat.defaultModel"]
        XCTAssertTrue(model.waitForExistence(timeout: 5), app.debugDescription)
        model.tap()
        let choice = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "sample-b")).firstMatch
        XCTAssertTrue(choice.waitForExistence(timeout: 5), app.debugDescription)
        choice.tap()
        XCTAssertFalse(app.buttons["newChat.defaultAssistant"].exists)
        app.navigationBars["新对话默认设置"].buttons.firstMatch.tap()
        let closeSettings = app.navigationBars["服务商与设置"].buttons["完成"]
        if closeSettings.isHittable { closeSettings.tap() }
        app.openWorkspaceLibrary()
        app.selectWorkshopSection("好友")
        let person = app.buttons["林舟"]
        XCTAssertTrue(person.waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertTrue(app.buttons["与 林舟 私聊"].isHittable)
        XCTAssertFalse(app.buttons["邀请 林舟 进群"].exists)
        XCTAssertFalse(app.buttons["创建新群"].exists)
        app.buttons["与 林舟 私聊"].tap()
        XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "chatComposer.input").firstMatch.waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertTrue(app.buttons["chatComposer.model"].label.contains("sample-b"), app.debugDescription)
    }

    func testDeletingAChatRequiresConfirmationAndCancelPreservesHistory() {
        let app = launch()
        let chat = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "山路手记")).firstMatch
        XCTAssertTrue(chat.waitForExistence(timeout: 8), app.debugDescription)
        func requestDeletion() {
            app.pressForContextMenu(chat) { chat.press(forDuration: 1) }
            let delete = app.buttons["删除"].firstMatch
            XCTAssertTrue(delete.waitForExistence(timeout: 5))
            app.tapContextMenuItem(delete)
        }
        requestDeletion()
        let confirmation = app.alerts["删除这段对话？"]
        XCTAssertTrue(confirmation.waitForExistence(timeout: 5))
        confirmation.buttons["取消"].tap()
        XCTAssertTrue(chat.exists)
        requestDeletion()
        confirmation.buttons["删除"].tap()
        XCTAssertTrue(chat.waitForNonExistence(timeout: 5))
        let undo = app.buttons["history.undoDeletion"]
        XCTAssertTrue(undo.waitForExistence(timeout: 5), app.debugDescription)
        undo.tap()
        XCTAssertTrue(chat.waitForExistence(timeout: 5), app.debugDescription)
    }

    func testInspectorOpensSourceUsedByLatestReply() {
        let app = launch()
        app.openWorkspaceDrawerIfNeeded()
        let chat = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "山路手记")).firstMatch
        XCTAssertTrue(chat.waitForExistence(timeout: 8), app.debugDescription)
        chat.tap()
        let inspector = app.buttons["chat.inspector"]
        XCTAssertTrue(inspector.waitForExistence(timeout: 8), app.debugDescription)
        inspector.tap()
        let source = app.collectionViews.buttons.matching(identifier: "reading.citation.1").firstMatch
        for _ in 0..<3 where !source.isHittable { app.swipeUp() }
        XCTAssertTrue(source.isHittable, app.debugDescription)
        source.tap()
        XCTAssertTrue(app.staticTexts["reading.highlight"].waitForExistence(timeout: 8), app.debugDescription)
        app.buttons["reading.quote"].tap()
        XCTAssertTrue(app.staticTexts["chatComposer.quote"].label.contains("路边的草倒向同一侧"))
    }

    func testCodeOnlyCitationKeepsOpenableSavedSource() {
        let app = launch(extraArguments: ["-ui-test-code-only-citation"])
        let chat = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "山路手记")).firstMatch
        XCTAssertTrue(chat.waitForExistence(timeout: 8))
        chat.tap()
        let citation = app.buttons["reading.citation.1"]
        XCTAssertTrue(citation.waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertTrue(citation.label.contains("路边的草倒向同一侧"), citation.label)
        XCTAssertFalse(app.buttons["找到 1 段相关原文"].exists)
        XCTAssertFalse(app.links["〔原文 1〕"].exists)
        citation.tap()
        XCTAssertTrue(app.staticTexts["reading.highlight"].waitForExistence(timeout: 8), app.debugDescription)
    }

    func testCitationOpensOriginalAndQuotesIntoSameChat() {
        let app = launch()
        terminatePadAppBeforeRestoringOrientation(app)
        let chat = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "山路手记")).firstMatch
        if UIDevice.current.userInterfaceIdiom == .pad {
            let history = app.collectionViews["chat.history.list"]
            let footer = app.descendants(matching: .any).matching(identifier: "workspace.bottomDock").firstMatch
            XCTAssertTrue(history.waitForExistence(timeout: 8) && footer.exists, app.debugDescription)
            XCTAssertLessThanOrEqual(history.frame.maxY, footer.frame.minY + 1, "The history must scroll above the sidebar controls.")
            for _ in 0..<3 where !chat.isHittable || chat.frame.maxY > footer.frame.minY {
                history.swipeUp()
            }
        }
        XCTAssertTrue(chat.waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertTrue(chat.isHittable, app.debugDescription)
        chat.tap()
        // Saved evidence remains available even when an inline link is also present.
        let citation = app.links["〔原文 1〕"]
        XCTAssertTrue(citation.waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertTrue(app.buttons["reading.citation.1"].exists)
        if UIDevice.current.userInterfaceIdiom == .phone {
            let suggest = app.buttons["composer.suggestReply"]
            let model = app.buttons["chatComposer.model"].firstMatch
            XCTAssertTrue(suggest.isHittable && model.isHittable)
            XCTAssertEqual(suggest.frame.midY, model.frame.midY, accuracy: 2)
            XCTAssertLessThanOrEqual(model.frame.maxX, suggest.frame.minX + 1)
            XCTAssertEqual(app.buttons["reading.open"].label, "打开书籍")
        }
        capture("Book chat with direct source")
        if UIDevice.current.userInterfaceIdiom == .pad {
            let question = app.staticTexts["作者怎样写出雨后的变化？"]
            let timeline = app.scrollViews["chat.timeline"]
            XCTAssertTrue(question.isHittable)
            XCTAssertLessThan(question.frame.minY - timeline.frame.minY, 80)
        }
        citation.tap()
        XCTAssertTrue(app.staticTexts["reading.highlight"].waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertTrue(app.staticTexts["reading.highlight"].label.contains("草倒向同一侧"))
        if UIDevice.current.userInterfaceIdiom == .phone {
            let done = app.navigationBars["原文"].buttons["完成"]
            XCTAssertGreaterThan(done.frame.midY, app.frame.height * 0.3, "聊天里查原文应从半屏打开")
        }
        let location = app.staticTexts["reading.location"]
        XCTAssertTrue(location.label.contains("山路手记"), location.label)
        XCTAssertTrue(location.label.contains("溪边的旧路"), location.label)
        capture("Source-and-conversation")
        let followUp = app.buttons["reading.quote"]
        if UIDevice.current.userInterfaceIdiom == .pad {
            let gap = followUp.frame.minY - app.staticTexts["reading.highlight"].frame.maxY
            XCTAssertGreaterThanOrEqual(gap, -1)
            XCTAssertLessThan(gap, 24)
            XCTAssertEqual(followUp.label, "引用并追问")
        }
        followUp.tap()
        let input = app.descendants(matching: .any).matching(identifier: "chatComposer.input").firstMatch
        XCTAssertTrue(input.waitForExistence(timeout: 8))
        let quote = app.staticTexts["chatComposer.quote"]
        XCTAssertTrue(quote.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertTrue(quote.label.hasPrefix("路边的草倒向同一侧") && quote.label.contains("山路手记") && quote.label.contains("溪边的旧路"), quote.label)
        XCTAssertTrue(input.isHittable)
        XCTAssertGreaterThanOrEqual(input.frame.minY, quote.frame.maxY)
        XCTAssertLessThan(input.frame.minY - quote.frame.maxY, 80, "The quote should stay next to the input instead of filling the conversation.")
        if UIDevice.current.userInterfaceIdiom == .pad {
            app.typeText("Follow up")
            XCTAssertEqual(input.value as? String, "Follow up")
            let segmented = app.segmentedControls["reading.layoutMode"]
            if segmented.exists {
                segmented.buttons["沉浸阅读"].tap()
            } else {
                let menu = app.buttons["reading.layoutMode"]
                XCTAssertTrue(menu.waitForExistence(timeout: 5))
                menu.tap()
                app.buttons["沉浸阅读"].firstMatch.tap()
            }
            XCTAssertFalse(input.exists)
            followUp.tap()
            XCTAssertTrue(input.waitForExistence(timeout: 5))
            app.typeText(" again")
            XCTAssertEqual(input.value as? String, "Follow up again")
        }
        if UIDevice.current.userInterfaceIdiom == .phone {
            let question = "草为什么倒向同一侧？"
            input.typeText(question)
            XCTAssertEqual(input.value as? String, question)
            capture("Quote with question")
            let before = quote.label
            app.buttons["chatComposer.quote.expand"].tap()
            let full = app.staticTexts["chatComposer.quote.fullText"]
            XCTAssertTrue(full.waitForExistence(timeout: 5), app.debugDescription)
            XCTAssertEqual(full.label, "《山路手记》 · 溪边的旧路\n路边的草倒向同一侧")
            app.buttons["chatComposer.quote.done"].tap()
            XCTAssertTrue(full.waitForNonExistence(timeout: 5))
            XCTAssertEqual(quote.label, before)
            XCTAssertEqual(input.value as? String, question)
            app.openWorkspaceDrawerIfNeeded()
            XCTAssertTrue(app.navigationBars["历史"].waitForExistence(timeout: 5))
            XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 5))
        }
    }
}
