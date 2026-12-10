import XCTest

@MainActor
final class ReadingAndBallotFlowTests: XCTestCase {
    private func launch(personas: Bool = false, sourceLayout: Bool = false, showHistory: Bool = true,
                        extraArguments: [String] = []) -> XCUIApplication {
        continueAfterFailure = false
        let original = XCUIDevice.shared.orientation
        if UIDevice.current.userInterfaceIdiom == .pad {
            XCUIDevice.shared.orientation = .landscapeLeft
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
        let app = launch(extraArguments: ["-iosbox.pad.workspaceExpanded", "NO"])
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

    func testPadSidebarRemembersWorkspaceDisclosureAndOffersBatchManagement() throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .pad)
        let app = launch()
        let workspace = app.buttons["pad.space.chat"]
        let disclosure = app.descendants(matching: .any).matching(identifier: "pad.space.disclosure").firstMatch
        let initiallyExpanded = workspace.isHittable
        disclosure.tap()
        if initiallyExpanded { XCTAssertTrue(workspace.waitForNonExistence(timeout: 5)) }
        else { XCTAssertTrue(workspace.waitForExistence(timeout: 5)) }
        app.terminate()
        app.launch()
        app.openWorkspaceDrawerIfNeeded()
        XCTAssertTrue(disclosure.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertEqual(workspace.isHittable, !initiallyExpanded)
        disclosure.tap()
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
        app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "sample-b")).firstMatch.tap()
        XCTAssertTrue(model.label.contains("sample-b"), model.label)
        let input = app.descendants(matching: .any).matching(identifier: "chatComposer.input").firstMatch
        XCTAssertEqual(input.value as? String, "帮我把这份走访笔记整理成三个要点。")
        drawer.tap()
        XCTAssertTrue(thinking.waitForExistence(timeout: 5))
        app.buttons["收起工具面板"].tap()
        model.tap()
        app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "sample-a")).firstMatch.tap()
        XCTAssertTrue(model.label.contains("sample-a"), model.label)
        XCTAssertFalse(app.staticTexts["chatComposer.connectionHint"].exists)
        XCTAssertEqual(input.value as? String, "帮我把这份走访笔记整理成三个要点。")
    }

    func testOpenComparisonPickerFromTheWritingEditorAndKeepTheDraft() {
        let app = launch(personas: true, showHistory: false,
                         extraArguments: ["-ui-test-model-details", "-iosbox.pref.simpleDailyMode", "YES"])
        XCTAssertFalse(app.buttons["双盲对比"].exists)
        let input = tapWritingDraftControl(app.buttons["chatComposer.compareModels"], in: app)
        let picker = app.navigationBars["选择并发对比模型"]
        XCTAssertTrue(picker.waitForExistence(timeout: 8), app.debugDescription)
        if UIDevice.current.userInterfaceIdiom == .phone {
            XCTAssertLessThan(picker.frame.midY, app.frame.height * 0.25)
        }
        picker.buttons["关闭"].tap()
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
        XCTAssertTrue(app.staticTexts["思考"].exists)
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "模型能力可能根据名称推测")).firstMatch.exists)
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
        input.typeText("x" + XCUIKeyboardKey.delete.rawValue)
        XCTAssertEqual(input.value as? String, expected)
        tapAfterKeyboardLayout(control, beside: input, in: app)
        return input
    }

    private func tapAfterKeyboardLayout(_ control: XCUIElement, beside input: XCUIElement, in app: XCUIApplication) {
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

        let voice = app.buttons["chatComposer.voice"]
        XCTAssertTrue(voice.exists)
        voice.tap()
        XCTAssertTrue(app.buttons["语音输入"].exists)
        app.buttons["chatComposer.liveCall"].tap()
        let call = app.navigationBars["实时通话"]
        XCTAssertTrue(call.waitForExistence(timeout: 8), app.debugDescription)
        call.buttons["关闭"].tap()
        XCTAssertTrue(voice.waitForExistence(timeout: 5))
        voice.tap()
        app.buttons["音频纪要"].tap()
        XCTAssertTrue(app.navigationBars["录音与音频转会议纪要"].waitForExistence(timeout: 8))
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
        paragraph.coordinate(withNormalizedOffset: CGVector(dx: 0.13, dy: 0.50)).press(forDuration: 1.0)
        let savePassage = app.buttons["摘录与批注"]
        XCTAssertTrue(savePassage.waitForExistence(timeout: 5), app.debugDescription)
        savePassage.tap()
        let note = app.descendants(matching: .any).matching(identifier: "reading.noteText").firstMatch
        XCTAssertTrue(note.waitForExistence(timeout: 6))
        note.tap()
        note.typeText("A walking route")
        app.navigationBars.buttons["保存"].tap()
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

        highlight.coordinate(withNormalizedOffset: CGVector(dx: 0.13, dy: 0.50)).press(forDuration: 1.0)
        app.buttons["选择文本"].tap()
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
        app.navigationBars.buttons["保存"].tap()
        notes.tap()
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
        let other = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "sample-b")).firstMatch
        XCTAssertTrue(other.waitForExistence(timeout: 8), app.debugDescription)
        other.tap()
        XCTAssertTrue(model.label.contains("sample-b"), model.label)
        XCTAssertEqual(input.value as? String, "draft")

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
    }

    func testOpeningPageFillsTallViewportWithEarlierCompactRows() throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .pad)
        let app = openLongTimeline(extra: ["-ui-test-compact-timeline"])
        let timeline = app.scrollViews["chat.timeline"]
        // The seventh row from the end only appears after extending the six-row opening page.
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
        func checkDraft() {
            XCTAssertEqual(input.value as? String, "7194")
            let keyboard = app.keyboards.firstMatch
            XCTAssertTrue(keyboard.waitForExistence(timeout: 5))
            XCTAssertTrue(keyboard.keys["q"].wait(for: \.isHittable, toEqual: true, timeout: 5))
            print("Duo composer \(input.frame) and keyboard \(keyboard.frame)")
            XCTAssertLessThanOrEqual(input.frame.maxY, keyboard.frame.minY, "The input must stay visible above the keyboard")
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
        awaitPose(.regular, "reopened with keyboard")
        checkDraft()
        XCTAssertTrue(chapter.label.contains("溪边的旧路"))
        checkPlace()
        awaitPose(.compact, "refolded with keyboard")
        checkDraft()
        app.typeText("2")
        XCTAssertEqual(input.value as? String, "71942")
    }

    func testStreamingReplyFollowsUntilReadingHistoryAndResumesAtLatest() throws {
        try verifyChangingTimeline(transcript: false)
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
        let isPad = UIDevice.current.userInterfaceIdiom == .pad
        let buttons = isPad ? list.buttons : app.buttons
        let chat = buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "山路手记")).firstMatch
        if isPad {
            XCTAssertTrue(list.waitForExistence(timeout: 8))
            for _ in 0..<4 {
                if chat.exists {
                    let frame = chat.frame
                    if !frame.isEmpty && list.frame.contains(CGPoint(x: frame.midX, y: frame.midY)) { break }
                }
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
        if UIDevice.current.userInterfaceIdiom == .phone {
            XCTAssertTrue(element.wait(for: \.isHittable, toEqual: true, timeout: 6), element.description, file: file, line: line)
            return
        }
        let visible = NSPredicate { candidate, _ in
            guard let element = candidate as? XCUIElement, element.exists else { return false }
            let frame = element.frame
            return !frame.isEmpty && frame.minX.isFinite && frame.minY.isFinite && element.isHittable
        }
        let wait = XCTNSPredicateExpectation(predicate: visible, object: element)
        XCTAssertEqual(XCTWaiter.wait(for: [wait], timeout: 8), .completed, element.description, file: file, line: line)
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
        let anchor = try XCTUnwrap(prompts.allElementsBoundByIndex.first(where: { $0.isHittable }))
        let label = anchor.label
        let y = anchor.frame.midY
        advance.tap()
        XCTAssertTrue(advance.label.contains("2"))
        XCTAssertTrue(latest.isHittable)
        XCTAssertFalse(tail(2).isHittable)
        let samePrompt = timeline.staticTexts[label]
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
        let input = app.descendants(matching: .any).matching(identifier: "chatComposer.input").firstMatch
        input.typeText("draft")
        let model = app.buttons["chatComposer.model"]
        model.tap()
        app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "sample-b")).firstMatch.tap()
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

    func testReplyDetailsAndPDFLiveInMoreMenu() throws {
        let app = try openPhoneReply()
        let more = app.buttons["reply.more"]
        XCTAssertTrue(more.waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["reply.details"].exists)
        XCTAssertFalse(app.buttons["reply.bookmark"].exists)
        more.tap()
        XCTAssertTrue(app.buttons["导出 PDF 文档"].exists)
        XCTAssertFalse(app.buttons["导出分享长图"].exists)
        app.buttons["回复详情"].tap()
        let model = app.descendants(matching: .any)["reply.details.model"]
        XCTAssertTrue(model.waitForExistence(timeout: 5), app.debugDescription)
        let close = app.buttons["reply.details.close"]
        if !close.isHittable { app.swipeUp() }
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

    func testPhoneComparisonKeepsRegenerateUnderMore() throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .phone)
        let app = launch(personas: true)
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "访谈笔记")).firstMatch.tap()
        let more = app.buttons.matching(identifier: "reply.more").firstMatch
        XCTAssertTrue(more.waitForExistence(timeout: 6))
        XCTAssertFalse(app.buttons["reply.regenerate"].exists)
        more.tap()
        let regenerate = app.buttons["重答"]
        XCTAssertTrue(regenerate.waitForExistence(timeout: 6), app.debugDescription)
        XCTAssertFalse(app.buttons["chatComposer.model"].exists)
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
        for id in ["reply.copy", "reply.followUp", "reply.more"] {
            let item = app.buttons[id]
            XCTAssertTrue(item.isHittable, id)
            XCTAssertGreaterThanOrEqual(item.frame.width, 44, id)
            XCTAssertGreaterThanOrEqual(item.frame.height, 44, id)
        }
        XCTAssertFalse(app.buttons["朗读回复"].exists)
        capture("Reply actions with large text")
        more.tap()
        for title in ["朗读回复", "选择文本", "复制 Markdown 原文"] {
            XCTAssertTrue(app.buttons[title].waitForExistence(timeout: 4), title)
        }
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
        XCTAssertTrue(badge.exists)
        XCTAssertGreaterThan(title.frame.width, row.frame.width * 0.35)
        XCTAssertGreaterThanOrEqual(badge.frame.minY, title.frame.maxY - 1)
        capture("Conversation titles at large text")
    }

    func testNewTopicKeepsDraftAndEarlierMessages() {
        let app = launch()
        app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "山路手记")).firstMatch.tap()
        let input = app.descendants(matching: .any).matching(identifier: "chatComposer.input").firstMatch
        XCTAssertTrue(input.waitForExistence(timeout: 8), app.debugDescription)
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
        XCTAssertTrue(app.staticTexts["已清除上文，以下开启新话题"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["作者怎样写出雨后的变化？"].exists)
        XCTAssertEqual(input.value as? String, "保留这份草稿")
    }

    func testDirectoryShowsPeopleAndBookFriendsAndKeepsShelfSeparate() {
        let app = launch(personas: true, sourceLayout: true, extraArguments: ["-iosbox.pref.moduleGroupChatEnabled", "YES", "-iosbox.pref.moduleEnglishCoachEnabled", "YES"])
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
        XCTAssertTrue(app.buttons["newChat.defaultAssistant"].exists)
        app.navigationBars["新对话默认设置"].buttons.firstMatch.tap()
        let closeSettings = app.navigationBars["服务商与设置"].buttons["完成"]
        if closeSettings.isHittable { closeSettings.tap() }
        app.openWorkspaceLibrary()
        app.selectWorkshopSection("好友")
        let person = app.buttons["林舟"]
        XCTAssertTrue(person.waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertTrue(app.buttons["与 林舟 私聊"].isHittable)
        app.buttons["邀请 林舟 进群"].tap()
        XCTAssertTrue(app.buttons["创建新群"].waitForExistence(timeout: 5), app.debugDescription)
        app.navigationBars["邀请进群"].buttons["取消"].tap()
        app.buttons["与 林舟 私聊"].tap()
        XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "chatComposer.input").firstMatch.waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertTrue(app.buttons["chatComposer.model"].label.contains("sample-b"), app.debugDescription)
    }

    func testDeletingAChatRequiresConfirmationAndCancelPreservesHistory() {
        let app = launch()
        let chat = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "山路手记")).firstMatch
        XCTAssertTrue(chat.waitForExistence(timeout: 8), app.debugDescription)
        func requestDeletion() {
            chat.press(forDuration: 1)
            let delete = app.buttons["删除"].firstMatch
            XCTAssertTrue(delete.waitForExistence(timeout: 5))
            delete.tap()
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
        let source = app.buttons["reading.citation.1"]
        for _ in 0..<3 where !source.isHittable { app.swipeUp() }
        XCTAssertTrue(source.isHittable, app.debugDescription)
        source.tap()
        XCTAssertTrue(app.staticTexts["reading.highlight"].waitForExistence(timeout: 8), app.debugDescription)
        app.buttons["reading.quote"].tap()
        XCTAssertTrue(app.staticTexts["chatComposer.quote"].label.contains("路边的草倒向同一侧"))
    }

    func testCitationOpensOriginalAndQuotesIntoSameChat() {
        let app = launch()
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
        // A passage already linked inline as a footnote is not repeated in a "found N passages" list.
        let citation = app.links["〔原文 1〕"]
        XCTAssertTrue(citation.waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertFalse(app.buttons["找到 1 段相关原文"].exists)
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
        XCTAssertTrue(quote.label.contains("山路手记") && quote.label.contains("溪边的旧路") && quote.label.contains("路边的草倒向同一侧"), quote.label)
        XCTAssertTrue(input.isHittable)
        XCTAssertGreaterThanOrEqual(input.frame.minY, quote.frame.maxY)
        XCTAssertLessThan(input.frame.minY - quote.frame.maxY, 80, "The quote should stay next to the input instead of filling the conversation.")
        if UIDevice.current.userInterfaceIdiom == .pad {
            app.typeText("Follow up")
            XCTAssertEqual(input.value as? String, "Follow up")
            app.segmentedControls["reading.layoutMode"].buttons["沉浸阅读"].tap()
            XCTAssertFalse(input.exists)
            followUp.tap()
            XCTAssertTrue(input.waitForExistence(timeout: 5))
            app.typeText(" again")
            XCTAssertEqual(input.value as? String, "Follow up again")
        }
        if UIDevice.current.userInterfaceIdiom == .phone {
            app.openWorkspaceDrawerIfNeeded()
            XCTAssertTrue(app.navigationBars["历史"].waitForExistence(timeout: 5))
            XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 5))
        }
    }
}
