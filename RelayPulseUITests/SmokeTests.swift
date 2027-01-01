import XCTest

/// Opens the app on the demo fleet (no server is contacted), walks the screens
/// changed in 1.0.14 and saves a screenshot of each step. Runs on a cloud Mac
/// in the iOS Simulator (.github/workflows/build.yml); the pictures are the
/// "does it look right" check before anything goes to TestFlight.
final class SmokeTests: XCTestCase {
    private let shots = (ProcessInfo.processInfo.environment["SIMULATOR_HOST_HOME"] ?? NSTemporaryDirectory()) + "/rp-shots"

    override func setUp() {
        continueAfterFailure = true
    }

    private func shot(_ name: String) {
        let image = XCUIScreen.main.screenshot()
        try? FileManager.default.createDirectory(atPath: shots, withIntermediateDirectories: true)
        try? image.pngRepresentation.write(to: URL(fileURLWithPath: "\(shots)/\(name).png"))
        let a = XCTAttachment(screenshot: image)
        a.name = name
        a.lifetime = .keepAlways
        add(a)
    }

    private func launch(_ extra: [String] = []) -> XCUIApplication {
        let app = XCUIApplication()
        // No "-appearance" argument: it would outrank the Settings picker the test taps.
        app.launchArguments += ["-demoMode", "YES"] + extra
        app.launch()
        let demo = app.buttons["Try Demo Fleet"]
        if demo.waitForExistence(timeout: 4) { demo.tap() }
        return app
    }

    private func open(_ app: XCUIApplication, _ title: String) {
        let row = app.staticTexts[title].firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 10), "\(title) row in the menu")
        row.tap()
    }

    private func back(_ app: XCUIApplication) {
        let b = app.navigationBars.buttons.element(boundBy: 0)
        if b.exists { b.tap() }
    }

    func testScreens() {
        let app = launch()
        XCTAssertTrue(app.staticTexts["Servers"].waitForExistence(timeout: 15), "main menu shows")
        shot("01-menu")

        open(app, "Servers")
        XCTAssertTrue(app.staticTexts["web-01"].waitForExistence(timeout: 10), "demo relays listed")
        shot("02-servers")

        // Range search: demo names end in 01 / 02; "2-2" keeps the 02 ones only.
        app.swipeDown()
        let search = app.searchFields.firstMatch
        if search.waitForExistence(timeout: 5) {
            search.tap()
            search.typeText("2-2")
            XCTAssertTrue(app.staticTexts["web-02"].waitForExistence(timeout: 5), "web-02 matches 2-2")
            XCTAssertFalse(app.staticTexts["web-01"].exists, "web-01 is filtered out by 2-2")
            shot("03-range-search")
            // iOS 26 closes the search with an X ("close") instead of "Cancel".
            for t in ["Cancel", "Close", "close"] where app.buttons[t].firstMatch.exists { app.buttons[t].firstMatch.tap(); break }
        } else {
            XCTFail("search field not found")
        }
        back(app)

        open(app, "Fleet Health")
        shot("04-fleet-health")
        back(app)

        open(app, "Settings")
        let dark = app.buttons["Dark"].firstMatch
        if !dark.waitForExistence(timeout: 5) { app.swipeUp() }
        XCTAssertTrue(dark.waitForExistence(timeout: 5), "Appearance picker in Settings")
        if dark.exists { dark.tap() }
        shot("05-settings-dark")
        back(app)

        open(app, "Servers")
        _ = app.staticTexts["web-01"].waitForExistence(timeout: 10)
        shot("06-servers-dark")
    }

    /// 1.0.18: uptime chips and the reset banner, Payments, Check now.
    func testUptimeAndPayments() {
        let app = launch(["-demoRelays", "YES"])
        open(app, "Servers")
        XCTAssertTrue(app.staticTexts["web-01"].waitForExistence(timeout: 10), "demo relays listed")
        shot("07-uptime-chips")
        let banner = app.buttons.matching(NSPredicate(format: "label CONTAINS 'started over'")).firstMatch
        XCTAssertTrue(banner.exists, "reset banner shows")
        if banner.exists { banner.tap(); shot("08-reset-open"); banner.tap() }
        let five = app.buttons.matching(NSPredicate(format: "label BEGINSWITH '5 pts'")).firstMatch
        XCTAssertTrue(five.waitForExistence(timeout: 5), "5 pts chip shows")
        if five.exists {
            five.tap()
            XCTAssertTrue(app.staticTexts["web-01"].waitForExistence(timeout: 5), "web-01 has 5 points")
            XCTAssertFalse(app.staticTexts["mail-01"].exists, "mail-01 started over, so it is filtered out")
            shot("09-five-points")
            app.staticTexts["web-01"].firstMatch.tap()
            XCTAssertTrue(app.buttons["Check now"].waitForExistence(timeout: 5), "Check now on the server page")
            shot("10-detail")
            app.swipeUp()
            shot("11-detail-down")
            back(app)
            if five.exists { five.tap() }
        }
        let earns = app.buttons.matching(NSPredicate(format: "label BEGINSWITH '0.1–0.3'")).firstMatch
        XCTAssertTrue(earns.waitForExistence(timeout: 5), "earnings chip shows")
        if earns.exists {
            earns.tap()
            XCTAssertFalse(app.staticTexts["web-01"].waitForExistence(timeout: 2), "web-01 earns less, so it is filtered out")
            shot("19-earnings-chip")
            earns.tap()
            XCTAssertTrue(app.staticTexts["web-01"].waitForExistence(timeout: 5), "tapping again shows all")
        }
        back(app)
        if !app.staticTexts["Payments"].firstMatch.waitForExistence(timeout: 5) { app.swipeUp() }
        open(app, "Payments")
        XCTAssertTrue(app.staticTexts["Per month"].waitForExistence(timeout: 5), "payments page opens")
        shot("12-payments")
        back(app)
        open(app, "Rewards")
        XCTAssertTrue(app.staticTexts["ANYONE rewards"].waitForExistence(timeout: 5), "rewards page opens")
        shot("15-rewards")
        app.swipeUp()
        for t in ["Staking", "Claim history", "Locations"] {
            let b = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", t)).firstMatch
            if b.exists && b.isHittable { b.tap() }
        }
        shot("16-rewards-open")
        app.swipeUp()
        shot("17-rewards-end")
        back(app)
        open(app, "Profit / Cost")
        shot("18-profit")
        back(app)
        if !app.staticTexts["Settings"].firstMatch.waitForExistence(timeout: 5) { app.swipeUp() }
        open(app, "Settings")
        shot("13-settings")
        app.swipeUp()
        shot("14-settings-down")
    }
}
