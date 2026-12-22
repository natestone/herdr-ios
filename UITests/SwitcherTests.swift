import XCTest

/// The title of a terminal lists the other terminals in its space (HERDR_DEMO=1).
final class SwitcherTests: XCTestCase {
    override func setUp() { continueAfterFailure = false }

    private func shot(_ name: String) {
        let a = XCTAttachment(screenshot: XCUIScreen.main.screenshot()); a.name = name; a.lifetime = .keepAlways; add(a)
    }

    func testTitleSwitchesToAnotherTerminalInTheSpace() {
        let app = XCUIApplication()
        app.launchEnvironment["HERDR_DEMO"] = "1"
        app.launchEnvironment["HERDR_DEBUG_OPEN"] = "t17"
        app.launch()
        let deny = XCUIApplication(bundleIdentifier: "com.apple.springboard").buttons["Don’t Allow"]
        if deny.waitForExistence(timeout: 4) { deny.tap() }

        let title = app.buttons["switch-terminal"]
        XCTAssertTrue(title.waitForExistence(timeout: 8), "no switch button in the top bar")
        shot("1-terminal")
        title.tap()
        let other = app.buttons["switch-to-t15"]
        XCTAssertTrue(other.waitForExistence(timeout: 5), "the space's other terminal is not listed")
        XCTAssertTrue(app.buttons["switch-to-t17"].exists)
        XCTAssertFalse(app.buttons["switch-to-t14"].exists, "a terminal from another space is listed")
        shot("2-switcher")
        other.tap()
        XCTAssertTrue(app.buttons["switch-terminal"].waitForExistence(timeout: 5))
        sleep(2)
        shot("3-switched")
        XCTAssertTrue(app.buttons["switch-terminal"].label.contains("OAuth"), "still on the first terminal: \(app.buttons["switch-terminal"].label)")
        // Back leads to the list, not to the terminal that was replaced.
        app.navigationBars.buttons.element(boundBy: 0).tap()
        sleep(1)
        shot("4-back")
        XCTAssertFalse(app.buttons["switch-terminal"].exists)
    }
}
