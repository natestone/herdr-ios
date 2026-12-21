import XCTest

/// Taps on links in the demo terminal and chat (HERDR_DEMO=1, HERDR_DEMO_LINKS=1):
/// a web address goes to the browser, a file link opens the viewer.
final class LinkTapTests: XCTestCase {
    override func setUp() { continueAfterFailure = false }

    private func launch(_ address: String) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["HERDR_DEMO"] = "1"
        app.launchEnvironment["HERDR_DEMO_LINKS"] = "1"
        app.launchEnvironment["HERDR_DEBUG_OPEN"] = address
        app.launch()
        let deny = XCUIApplication(bundleIdentifier: "com.apple.springboard").buttons["Don’t Allow"]
        if deny.waitForExistence(timeout: 4) { deny.tap() }
        sleep(2)
        return app
    }

    private func shot(_ app: XCUIApplication, _ name: String) {
        let a = XCTAttachment(screenshot: XCUIScreen.main.screenshot()); a.name = name; a.lifetime = .keepAlways; add(a)
    }

    private func tap(_ app: XCUIApplication, x: CGFloat, y: CGFloat) {
        app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: x, dy: y)).tap()
    }

    private var safari: XCUIApplication { XCUIApplication(bundleIdentifier: "com.apple.mobilesafari") }

    private func viewerShows(_ app: XCUIApplication, _ name: String) -> Bool {
        app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", name)).firstMatch.waitForExistence(timeout: 8)
    }

    func testTerminalWebLinkOpensBrowser() {
        let app = launch("t17")
        tap(app, x: 200, y: 145)
        XCTAssertTrue(safari.wait(for: .runningForeground, timeout: 10), "the browser did not open")
    }

    func testTerminalWrappedWebLinkOpensBrowser() {
        let app = launch("t17")
        tap(app, x: 60, y: 306)      // a middle row of a link that runs over five
        XCTAssertTrue(safari.wait(for: .runningForeground, timeout: 10), "the browser did not open")
    }

    func testTerminalFileLinkOpensViewer() {
        let app = launch("t17")
        tap(app, x: 200, y: 234)     // the second row of machine:/path
        // The whole path, across both rows and up to the last cell of each.
        let shown = viewerShows(app, "sssss/shot_2.png")
        shot(app, "terminal-file")
        XCTAssertTrue(shown, "the viewer did not open")
    }

    func testChatLinks() {
        let app = launch("t18")
        let file = app.links.matching(NSPredicate(format: "label CONTAINS 'shot_2.png'")).firstMatch
        shot(app, "chat")
        XCTAssertTrue(file.waitForExistence(timeout: 8), "the file link is not a link in chat")
        file.tap()
        XCTAssertTrue(viewerShows(app, "shot_2.png"), "the viewer did not open from chat")
    }
}
