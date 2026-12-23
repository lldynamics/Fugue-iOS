import XCTest

@MainActor
final class WorkspacePhaseFlowTests: XCTestCase {
    private let projectID = UUID().uuidString
    private let taskID = UUID().uuidString

    private func launch(_ options: [String] = [], projects: Bool = false) -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-ui-test-workspaces", "-ui-test-saved-library", "-ui-test-source-layout",
                               "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"] + options
        if projects {
            app.launchEnvironment["UI_TEST_PROJECT_ID"] = projectID
            app.launchEnvironment["UI_TEST_PROJECT_TASK_ID"] = taskID
        }
        app.launch()
        return app
    }

    private func snap(_ name: String) {
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }

    private func tap(_ id: String, _ app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        let button = app.buttons[id].firstMatch
        XCTAssertTrue(button.waitForExistence(timeout: 8), app.debugDescription, file: file, line: line)
        button.tap()
    }

    private func waitForText(_ text: String, in field: XCUIElement) {
        let expected = NSPredicate(format: "value == %@", text)
        wait(for: [XCTNSPredicateExpectation(predicate: expected, object: field)], timeout: 7)
    }

    func testDocumentRecoversAfterProcessExitAndPreviewsChangesBeforeRestore() throws {
        let app = launch(["-ui-test-empty-workspace", "-ui-test-workspace-store=\(UUID().uuidString)"])
        app.openWorkspaceLibrary()
        tap("library.documents", app)
        tap("documents.new", app)
        let title = app.textFields["documents.title"].firstMatch
        let editor = app.textViews["documents.body"].firstMatch
        XCTAssertTrue(title.waitForExistence(timeout: 6))
        title.tap()
        title.typeText("PhaseNote")
        waitForText("PhaseNote", in: title)
        waitForSettledKeyboard(in: app, nextTo: editor)
        editor.coordinate(withNormalizedOffset: CGVector(dx: 0.1, dy: 0.08)).tap()
        waitForSettledKeyboard(in: app, nextTo: editor)
        editor.typeText("First")
        waitForText("First", in: editor)
        tap("documents.save", app)
        XCTAssertTrue(app.buttons["documents.save"].wait(for: \.isEnabled, toEqual: false, timeout: 6))
        XCTAssertTrue(app.descendants(matching: .any)["documents.saved"].firstMatch.waitForExistence(timeout: 5))
        editor.typeText(" second")
        waitForText("First second", in: editor)
        let status = app.staticTexts["documents.draftStatus"]
        XCTAssertTrue(status.wait(for: \.label, toEqual: "草稿已保存在本机", timeout: 8), app.debugDescription)
        snap("Document autosave")
        app.terminate()
        app.launch()
        app.openWorkspaceLibrary()
        tap("library.documents", app)
        let recover = app.buttons["documents.recover"].firstMatch
        XCTAssertTrue(recover.waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertTrue(recover.label.contains("PhaseNote"))
        snap("Recovered draft and saved document")
        recover.tap()
        waitForText("First second", in: editor)
        tap("documents.save", app)
        tap("documents.history", app)
        tap("documents.version.0", app)
        XCTAssertTrue(app.staticTexts["documents.diff"].waitForExistence(timeout: 6), app.debugDescription)
        XCTAssertTrue(app.staticTexts["First second"].exists)
        XCTAssertTrue(app.staticTexts["First"].exists)
        snap("Preview version difference")
        tap("documents.restore", app)
        tap("恢复到编辑区", app)
        waitForText("First", in: editor)
        tap("撤销恢复", app)
        waitForText("First second", in: editor)
        XCTAssertFalse(app.buttons["documents.save"].isEnabled)
        tap("documents.close", app)
        XCTAssertTrue(app.buttons["documents.new"].waitForExistence(timeout: 6))
        XCTAssertFalse(recover.exists)
    }

    func testSelectionSurvivesNewKeywordAndScopeAndOpensOneUnsentDraft() {
        let app = launch()
        app.openWorkspaceLibrary()
        tap("library.search", app)
        let search = app.textFields["library.saved.search"]
        XCTAssertTrue(search.waitForExistence(timeout: 8))
        search.tap()
        search.typeText("BRIDGEQA17")
        let scope = app.segmentedControls["library.search.scope"]
        scope.buttons["已保存"].tap()
        tap("library.find.select", app)
        let selected = app.buttons["library.find.selected"].firstMatch
        XCTAssertTrue(selected.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertTrue(selected.label.contains("1"))
        tap("清除搜索", app)
        let saved = app.staticTexts["BRIDGEQA17｜只引用这一条收藏。"]
        XCTAssertTrue(saved.waitForExistence(timeout: 6), app.debugDescription)
        let selectionControls = app.buttons.matching(identifier: "library.find.select").allElementsBoundByIndex
        XCTAssertEqual(selectionControls.filter(\.isSelected).count, 1)
        scope.buttons["书架"].tap()
        search.tap()
        search.typeText("晒茶的竹匾")
        tap("library.find.select", app)
        XCTAssertTrue(selected.label.contains("2"))
        selected.tap()
        for marker in ["BRIDGEQA17", "晒茶的竹匾"] {
            let item = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", marker)).firstMatch
            XCTAssertTrue(item.waitForExistence(timeout: 6), app.debugDescription)
        }
        XCTAssertEqual(app.buttons.matching(identifier: "library.find.remove").count, 2)
        snap("Mixed sources in selection order")
        app.navigationBars["已选资料"].buttons["完成"].tap()
        tap("library.find.compose", app)
        tap("chatComposer.quotes", app)
        for marker in ["BRIDGEQA17", "晒茶的竹匾"] {
            XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", marker)).firstMatch.waitForExistence(timeout: 6))
        }
    }

    func testProjectTaskURLAndDirectoryOpenTheOriginalSource() throws {
        let app = launch(projects: true)
        app.openWorkspaceLibrary()
        tap("library.tasks", app)
        tap("project.directory.task", app)
        let task = app.buttons["project.task.toggle"].firstMatch
        XCTAssertTrue(task.waitForExistence(timeout: 7))
        XCTAssertTrue(task.label.contains("Review 39"))
        XCTAssertTrue(app.staticTexts["当前待办"].exists, app.debugDescription)
        XCTAssertTrue(app.staticTexts["Confirmed 39"].exists)
        XCTAssertLessThan(task.frame.minY, app.staticTexts["Confirmed 39"].frame.minY)
        snap("Project with linked task")
        tap("project.task.actions", app)
        XCTAssertTrue(app.buttons["存入提醒事项"].waitForExistence(timeout: 5))
        tap("project.task.source", app)
        let original = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "倒伏的草")).firstMatch
        let paragraph = app.textViews.matching(identifier: "reply.paragraph").firstMatch
        XCTAssertTrue(original.waitForExistence(timeout: 4) || paragraph.waitForExistence(timeout: 4), app.debugDescription)
        if !original.exists { XCTAssertTrue((paragraph.value as? String)?.contains("倒伏的草") == true) }
        XCUIDevice.shared.press(.home)
        app.open(try XCTUnwrap(URL(string: "iosbox://project-task/\(projectID)/\(taskID)")))
        XCTAssertTrue(task.waitForExistence(timeout: 10), app.debugDescription)
        XCTAssertTrue(task.label.contains("Review 39"))
        XCTAssertTrue(app.staticTexts["提醒对应的待办"].exists)
        task.tap()
        waitForText("已完成", in: task)
    }

    func testProjectSearchOffersExplicitProjectAndNeutralDrafts() {
        let app = launch(projects: true)
        app.openWorkspaceLibrary()
        tap("library.projects", app)
        let project = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Field Notes 39")).firstMatch
        XCTAssertTrue(project.waitForExistence(timeout: 6))
        project.tap()
        tap("项目内搜索", app)
        let search = app.searchFields.firstMatch
        XCTAssertTrue(search.waitForExistence(timeout: 6))
        search.tap()
        search.typeText("PAPERCLIP42")
        tap("library.find.select", app)
        tap("library.find.more", app)
        XCTAssertTrue(app.buttons["library.find.neutral"].waitForExistence(timeout: 4))
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.2)).tap()
        tap("library.find.project", app)
        let note = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "不会自动发送")).firstMatch
        XCTAssertTrue(note.waitForExistence(timeout: 6), app.debugDescription)
        snap("Confirm project scope")
        tap("创建项目草稿", app)
        let quote = app.staticTexts["chatComposer.quote"]
        XCTAssertTrue(quote.waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertTrue(quote.label.contains("PAPERCLIP42"))
    }

    func testExpandAndCollapseKeepTheSameDraftWithoutSending() throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .phone)
        let app = launch()
        tap("inbox.attach", app)
        tap("chatComposer.expand", app)
        let field = app.textViews["chatComposer.fullText"]
        XCTAssertTrue(field.waitForExistence(timeout: 6))
        field.tap()
        field.typeText("Line one\nLine two")
        waitForText("Line one\nLine two", in: field)
        snap("Long question editor")
        tap("chatComposer.collapse", app)
        let compact = app.descendants(matching: .any)["chatComposer.input"].firstMatch
        waitForText("Line one\nLine two", in: compact)
        tap("chatComposer.expand", app)
        waitForText("Line one\nLine two", in: field)
        tap("chatComposer.collapse", app)
        XCTAssertFalse(app.buttons["reply.more"].exists)
    }

    func testPadPopoverOpensFullEditorWithoutChangingTheConversation() throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .pad)
        let app = launch(["-ui-test-personas", "-iosbox.pref.simpleDailyMode", "NO"])
        let history = app.collectionViews["chat.history.list"]
        let row = history.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "山路手记")).firstMatch
        XCTAssertTrue(history.waitForExistence(timeout: 7), app.debugDescription)
        // With larger text the sidebar only materializes the first few conversations.
        for _ in 0..<6 where !row.isHittable { history.swipeUp() }
        XCTAssertTrue(row.waitForExistence(timeout: 7), app.debugDescription)
        XCTAssertTrue(row.isHittable, app.debugDescription)
        row.tap()
        tap("添加附件与能力", app)
        XCTAssertTrue(app.staticTexts["添加内容"].waitForExistence(timeout: 5))
        tap("chatComposer.expand", app)
        let field = app.textViews["chatComposer.fullText"]
        XCTAssertTrue(field.waitForExistence(timeout: 7), app.debugDescription)
        field.tap()
        field.typeText("Draft on iPad")
        waitForText("Draft on iPad", in: field)
        tap("chatComposer.collapse", app)
        XCTAssertTrue(field.waitForNonExistence(timeout: 5))
        XCTAssertFalse(app.staticTexts["添加内容"].exists)
        let compact = app.descendants(matching: .any)["chatComposer.input"].firstMatch
        waitForText("Draft on iPad", in: compact)
    }

    func testAppearanceShowsActiveModulesWithoutTheRetiredSalonSwitch() {
        let app = launch()
        app.openWorkspaceSettings()
        let prefs = app.collectionViews["settings.providerList"].buttons["阅读与交互偏好"]
        XCTAssertTrue(prefs.waitForExistence(timeout: 6))
        prefs.tap()
        let form = app.collectionViews["settings.appearance.form"]
        XCTAssertTrue(form.waitForExistence(timeout: 6))
        let module = form.switches["侧栏用量快捷入口"].firstMatch
        for _ in 0..<5 where !module.isHittable { form.swipeUp() }
        XCTAssertTrue(module.isHittable, app.debugDescription)
        XCTAssertTrue(form.switches["书中好友与角色目录"].exists)
        XCTAssertFalse(form.switches["圆桌沙龙"].exists)
    }

    func testReadingAndWorkHomePrioritiesAndDailyFeedback() throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .phone)
        let app = launch(["-home.focus", "reading"], projects: true)
        XCTAssertTrue(app.buttons["inbox.resumeReading"].waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertTrue(app.buttons["inbox.resumeReading"].label.contains("溪边的旧路"))
        XCTAssertTrue(app.buttons["inbox.reading"].firstMatch.exists)
        XCTAssertFalse(app.buttons["inbox.reading"].firstMatch.label.contains("山路手记"))
        XCTAssertTrue(app.buttons["inbox.bookshelf"].isHittable)
        for id in ["home.action.new-chat", "home.action.files", "home.action.voice-note", "home.action.scan-document"] {
            let item = app.buttons[id].firstMatch
            XCTAssertTrue(item.isHittable, id)
            XCTAssertGreaterThanOrEqual(item.frame.height, 44)
        }
        snap("Read first")
        app.segmentedControls["inbox.recents"].buttons["最近对话"].tap()
        XCTAssertTrue(app.buttons["inbox.archive"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["inbox.resume"].firstMatch.waitForExistence(timeout: 5))
        app.terminate()
        let work = launch(["-home.focus", "work"], projects: true)
        tap("inbox.resumeProject", work)
        XCTAssertTrue(work.buttons["project.resume"].waitForExistence(timeout: 6), work.debugDescription)
        work.navigationBars["Field Notes 39"].buttons.firstMatch.tap()
        work.navigationBars["我的项目"].buttons["关闭"].tap()
        work.openWorkspaceLibrary()
        tap("library.review", work)
        let summary = work.descendants(matching: .any)["study.today.summary"].firstMatch
        XCTAssertTrue(summary.waitForExistence(timeout: 7), work.debugDescription)
        XCTAssertTrue(summary.label.contains("今天"), summary.label)
        snap("Today review feedback")
    }

    func testConversationPriorityWithNoDraftKeepsAChatAheadOfNewerWork() throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .phone)
        let options = ["-ui-test-recent-project-no-draft", "-home.focus"]
        let work = launch(options + ["work"], projects: true)
        XCTAssertTrue(work.buttons["inbox.resumeProject"].waitForExistence(timeout: 8))
        XCTAssertFalse(work.buttons["inbox.resume"].exists)
        work.terminate()
        let app = launch(options + ["conversations"], projects: true)
        let chat = app.buttons["inbox.resumeRecent"]
        XCTAssertTrue(chat.waitForExistence(timeout: 8))
        XCTAssertFalse(app.buttons["inbox.resumeProject"].exists)
        XCTAssertFalse(app.buttons["inbox.resumeReading"].exists)
        XCTAssertTrue(app.buttons["home.action.new-chat"].isHittable)
        XCTAssertLessThan(chat.frame.maxY, app.buttons["home.action.new-chat"].frame.minY)
        snap("Conversation first without draft")
    }

    func testTodayReviewCountsCardsAndShowsNextDateAfterLastAnswer() {
        let app = launch(["-ui-test-review-day"])
        app.openWorkspaceLibrary()
        tap("library.review", app)
        let summary = app.descendants(matching: .any)["study.today.summary"].firstMatch
        XCTAssertTrue(summary.waitForExistence(timeout: 7))
        XCTAssertTrue(summary.label.contains("已完成 1 题，还剩 1 题"), summary.label)
        snap("Review progress")
        tap("如何标注引文出处？", app)
        tap("查看材料和上次回答", app)
        tap("独立完成", app)
        let finished = NSPredicate(format: "label CONTAINS %@ AND label CONTAINS %@", "已完成，共 2 题", "下次复习")
        wait(for: [XCTNSPredicateExpectation(predicate: finished, object: summary)], timeout: 8)
        XCTAssertFalse(app.buttons["如何标注引文出处？"].exists)
        snap("Review complete")
    }

    func testHomeFileActionOpensPickerAndCancellationDoesNotSend() throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .phone)
        let app = launch(["-ui-test-personas"])
        tap("home.action.files", app)
        let cancel = app.buttons.matching(NSPredicate(format: "label IN %@", ["取消", "Cancel"])).firstMatch
        XCTAssertTrue(cancel.waitForExistence(timeout: 10))
        cancel.tap()
        XCTAssertTrue(cancel.waitForNonExistence(timeout: 5))
        let input = app.descendants(matching: .any)["chatComposer.input"].firstMatch
        XCTAssertTrue(input.waitForExistence(timeout: 6))
        XCTAssertFalse(app.buttons["reply.more"].exists)
        // Without a model the composer only offers setup. Select a fixture so
        // Send's disabled state proves that cancelling left no sendable content.
        tap("chatComposer.model", app)
        tap("modelPicker.select.sample-a", app)
        let send = app.buttons["chatComposer.send"]
        XCTAssertTrue(send.waitForExistence(timeout: 6))
        XCTAssertFalse(send.isEnabled)
        input.tap()
        input.typeText("Unsent")
        waitForText("Unsent", in: input)
        XCTAssertTrue(send.wait(for: \.isEnabled, toEqual: true, timeout: 5))
        XCTAssertFalse(app.buttons["reply.more"].exists)
    }
}
