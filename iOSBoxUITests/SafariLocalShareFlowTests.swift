import XCTest

@MainActor
final class SafariLocalShareFlowTests: XCTestCase {
    func testSafariTextCanBeSavedAndReopenedWithoutSending() throws {
        #if targetEnvironment(simulator)
        guard UIDevice.current.userInterfaceIdiom == .pad,
              let fixture = ProcessInfo.processInfo.environment["FUGUE_QA_SAFARI_FIXTURE"] else {
            throw XCTSkip("Requires a disposable simulator and a local Safari fixture.")
        }
        continueAfterFailure = false
        let url = try XCTUnwrap(URL(string: fixture))
        XCTAssertEqual(url.host, "127.0.0.1")
        XCTAssertTrue(url.scheme == "http" || url.scheme == "https")
        let app = XCUIApplication()
        let safari = XCUIApplication(bundleIdentifier: "com.apple.mobilesafari")
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let title = "Fugue QA Reading Fixture"
        let marker = "FUGUE-QA-READ-314"
        app.launchArguments = ["-ui-test-workspaces", "-ui-test-empty-workspace",
                               "-ui-test-workspace-store=\(UUID().uuidString)",
                               "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        app.launch()
        let original = XCUIDevice.shared.orientation
        let initialLayout: UIDeviceOrientation = app.frame.width > app.frame.height ? .landscapeLeft : .portrait
        XCUIDevice.shared.orientation = .landscapeLeft
        addTeardownBlock { @MainActor in
            XCUIDevice.shared.orientation = original == .unknown ? initialLayout : original
        }

        // On its first launch Safari can focus an empty start page and drop the
        // incoming URL. Let the browser finish creating its toolbar first.
        safari.activate()
        let share = safari.buttons.matching(NSPredicate(format: "label IN %@ OR identifier IN %@", ["共享", "分享", "Share"], ["ShareButton", "ShareBarItem"])).firstMatch
        let address = safari.textFields.matching(NSPredicate(format: "identifier IN %@", ["TabBarItemTitle", "TabBarItemTitleContainer"])).firstMatch
        XCTAssertTrue(share.waitForExistence(timeout: 8) || address.waitForExistence(timeout: 4), safari.debugDescription)
        safari.open(url)
        XCTAssertTrue(safari.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", marker)).firstMatch.waitForExistence(timeout: 12),
                      safari.debugDescription)

        if !share.exists {
            XCTAssertTrue(address.waitForExistence(timeout: 6))
            address.press(forDuration: 0.7)
        }
        XCTAssertTrue(share.waitForExistence(timeout: 5), safari.debugDescription)
        XCTAssertTrue(share.wait(for: \.isEnabled, toEqual: true, timeout: 5), safari.debugDescription)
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
        let body = try XCTUnwrap(preview.value as? String)
        XCTAssertTrue(body.contains(marker), "Safari must hand over page text, not just its URL")
        let save = safari.buttons["share.saveDraft"].firstMatch
        // On smaller landscape iPads the sheet is much narrower than the Safari window.
        // Drag in the form margin so the text editor does not consume the gesture.
        let form = safari.collectionViews.containing(.textView, identifier: "发送内容预览").firstMatch
        XCTAssertTrue(form.waitForExistence(timeout: 5), safari.debugDescription)
        for _ in 0..<3 {
            if save.exists && save.isHittable { break }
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
        let restored = try XCTUnwrap(composer.value as? String)
        XCTAssertTrue(restored.contains(marker))
        // A previously opened tab can contain the same marker. Require the
        // current fixture's origin and full preview, without its private path.
        let origin = try XCTUnwrap(url.scheme) + "://127.0.0.1" + (url.port.map { ":\($0)" } ?? "")
        XCTAssertEqual(restored, origin + "\n\n" + body.trimmingCharacters(in: .whitespacesAndNewlines))
        #else
        throw XCTSkip("Simulator only.")
        #endif
    }
}
