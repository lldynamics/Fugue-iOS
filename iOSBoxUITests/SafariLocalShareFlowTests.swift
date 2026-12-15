import XCTest

@MainActor
final class SafariLocalShareFlowTests: XCTestCase {
    func testSafariTextCanBeSavedAndReopenedWithoutSending() throws {
        #if targetEnvironment(simulator)
        guard UIDevice.current.userInterfaceIdiom == .pad,
              let fixture = ProcessInfo.processInfo.environment["FUGUE_QA_SAFARI_FIXTURE"] else {
            throw XCTSkip("Requires a disposable simulator and a local Safari fixture.")
        }
        let url = try XCTUnwrap(URL(string: fixture))
        XCTAssertEqual(url.host, "127.0.0.1")
        continueAfterFailure = false
        let original = XCUIDevice.shared.orientation
        XCUIDevice.shared.orientation = .landscapeLeft
        addTeardownBlock { @MainActor in XCUIDevice.shared.orientation = original }
        let app = XCUIApplication()
        let safari = XCUIApplication(bundleIdentifier: "com.apple.mobilesafari")
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let title = "Fugue QA Reading Fixture"
        let marker = "FUGUE-QA-READ-314"
        app.launchArguments = ["-ui-test-workspaces", "-ui-test-empty-workspace",
                               "-ui-test-workspace-store=\(UUID().uuidString)",
                               "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        app.launch()
        safari.open(url)
        XCTAssertTrue(safari.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", marker)).firstMatch.waitForExistence(timeout: 12),
                      safari.debugDescription)

        let share = safari.buttons.matching(NSPredicate(format: "label IN %@ OR identifier IN %@", ["共享", "分享", "Share"], ["ShareButton", "ShareBarItem"])).firstMatch
        if !share.exists {
            let address = safari.textFields["TabBarItemTitle"].firstMatch
            XCTAssertTrue(address.waitForExistence(timeout: 6))
            address.press(forDuration: 0.7)
        }
        XCTAssertTrue(share.waitForExistence(timeout: 5), safari.debugDescription)
        share.tap()

        // Safari loads the system share service asynchronously on a fresh simulator.
        let activities = safari.collectionViews["activityCollectionView"].firstMatch
        if !activities.waitForExistence(timeout: 10) {
            _ = springboard.collectionViews["activityCollectionView"].firstMatch.waitForExistence(timeout: 5)
        }
        let appNames = NSPredicate(format: "label IN %@", ["夜奔", "Fugue"])
        func shareApp(in process: XCUIApplication) -> XCUIElement? {
            let cell = process.cells.matching(appNames).firstMatch
            if cell.waitForExistence(timeout: 2), cell.isHittable { return cell }
            let any = process.descendants(matching: .any).matching(appNames).firstMatch
            return any.exists && any.isHittable ? any : nil
        }
        var activity = shareApp(in: safari) ?? shareApp(in: springboard)
        if activity == nil {
            let more = safari.cells.matching(NSPredicate(format: "label IN %@", ["更多", "More"])).firstMatch
            if more.isHittable {
                more.tap()
                activity = shareApp(in: safari) ?? shareApp(in: springboard)
            }
        }
        try XCTUnwrap(activity, safari.debugDescription).tap()

        let preview = safari.textViews["发送内容预览"].firstMatch
        XCTAssertTrue(preview.waitForExistence(timeout: 10), safari.debugDescription)
        XCTAssertTrue((preview.value as? String)?.contains(marker) == true,
                      "Safari must hand over page text, not just its URL")
        let save = safari.buttons["share.saveDraft"].firstMatch
        // On smaller landscape iPads the sheet is much narrower than the Safari window.
        // Drag in the form margin so the text editor does not consume the gesture.
        let form = safari.collectionViews.containing(.textView, identifier: "发送内容预览").firstMatch
        XCTAssertTrue(form.waitForExistence(timeout: 5), safari.debugDescription)
        for _ in 0..<3 {
            if save.isHittable { break }
            let start = form.coordinate(withNormalizedOffset: CGVector(dx: 0.97, dy: 0.77))
            let end = form.coordinate(withNormalizedOffset: CGVector(dx: 0.97, dy: 0.35))
            start.press(forDuration: 0.1, thenDragTo: end)
        }
        XCTAssertTrue(save.isHittable, safari.debugDescription)
        save.tap()
        XCTAssertTrue(save.waitForNonExistence(timeout: 8))

        app.activate()
        let draft = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", title)).firstMatch
        XCTAssertTrue(draft.waitForExistence(timeout: 10), app.debugDescription)
        draft.tap()
        let composer = app.descendants(matching: .any).matching(identifier: "chatComposer.input").firstMatch
        XCTAssertTrue(composer.waitForExistence(timeout: 8), app.debugDescription)
        XCTAssertTrue((composer.value as? String)?.contains(marker) == true)
        #else
        throw XCTSkip("Simulator only.")
        #endif
    }
}
