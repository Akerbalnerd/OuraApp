import XCTest

/// Drives the app against the simulated ring: pairing, download, analysis, every screen, live
/// heart rate and the export to the simulator's Apple Health.
final class SampleDataTests: XCTestCase {
    private var app: XCUIApplication!

    override func setUp() {
        continueAfterFailure = false
        app = XCUIApplication()
        app.launchArguments = ["-sampleData", "-exportSampleData"]
    }

    private func keepScreenshot(_ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    /// A row's label and value can be one element, so match on part of the text.
    private func element(_ comparison: String, _ text: String) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "label \(comparison) %@", text)).firstMatch
    }

    private func waitForSync() {
        XCTAssertTrue(app.buttons["Sync"].waitForExistence(timeout: 120), "the first sync did not finish")
    }

    func testEveryScreenShowsData() {
        app.launch()
        waitForSync()
        XCTAssertTrue(app.staticTexts["Last night"].exists)
        XCTAssertFalse(app.alerts.firstMatch.exists)
        keepScreenshot("today")

        app.tabBars.buttons["Sleep"].tap()
        XCTAssertTrue(app.staticTexts["REM"].firstMatch.waitForExistence(timeout: 10))
        keepScreenshot("sleep")
        app.buttons["Earlier night"].tap()
        XCTAssertTrue(app.buttons["Later night"].isEnabled)

        app.tabBars.buttons["Trends"].tap()
        XCTAssertTrue(app.staticTexts["Trends"].waitForExistence(timeout: 10))
        keepScreenshot("trends")

        app.tabBars.buttons["Ring"].tap()
        XCTAssertTrue(element("CONTAINS", "82 %").waitForExistence(timeout: 10), app.debugDescription)
        keepScreenshot("ring")
    }

    func testLiveHeartRate() {
        app.launch()
        waitForSync()
        app.buttons["Live heart rate"].tap()
        let bpm = app.descendants(matching: .any)["live-bpm"].firstMatch
        XCTAssertTrue(bpm.waitForExistence(timeout: 20))
        keepScreenshot("live")
        app.buttons["Done"].tap()
        // The ring is free again for the next thing.
        app.buttons["Sync"].tap()
        waitForSync()
        XCTAssertFalse(app.alerts.firstMatch.exists)
    }

    func testExportToAppleHealth() {
        app.launch()
        waitForSync()
        app.tabBars.buttons["Ring"].tap()
        app.buttons["Connect Apple Health"].tap()
        let all = element("BEGINSWITH", "Turn On All")
        // On a freshly started simulator, iOS can give up before its own permission screen opens.
        if !all.waitForExistence(timeout: 60), app.staticTexts["Authorization session timed out"].exists {
            app.alerts.buttons["OK"].tap()
            app.buttons["Connect Apple Health"].tap()
        }
        XCTAssertTrue(all.waitForExistence(timeout: 60), app.debugDescription)
        all.tap()
        app.buttons["Allow"].firstMatch.tap()
        let updated = element("CONTAINS", "Updated")
        XCTAssertTrue(updated.waitForExistence(timeout: 120), app.debugDescription)
        XCTAssertFalse(app.alerts.firstMatch.exists)
        keepScreenshot("health")
    }
}
