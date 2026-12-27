import CoreLocation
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

    func testTools() {
        app.launch()
        waitForSync()
        app.tabBars.buttons["Tools"].tap()
        keepScreenshot("tools")

        open("Experiments")
        XCTAssertTrue(app.switches["Alcohol"].firstMatch.waitForExistence(timeout: 10))
        keepScreenshot("experiments")
        app.swipeUp()
        element("CONTAINS", "3 with, 4 without").tap()
        XCTAssertTrue(app.staticTexts["Clear difference"].firstMatch.waitForExistence(timeout: 10), app.debugDescription)
        keepScreenshot("result")
        goBack()
        goBack()

        open("Gestures")
        app.switches["Listen for gestures"].switches.firstMatch.tap()
        XCTAssertTrue(element("BEGINSWITH", "Double tap, ").waitForExistence(timeout: 30), app.debugDescription)
        keepScreenshot("gestures")
        goBack()

        open("Breathing")
        app.buttons["Start"].tap()
        let swing = app.staticTexts.matching(NSPredicate(format: "label == 'Swing'")).firstMatch
        XCTAssertTrue(swing.waitForExistence(timeout: 10))
        // Three breaths of ten seconds, and some time to stop listening for gestures.
        sleep(45)
        keepScreenshot("breathing")
        app.buttons["End"].tap()
        XCTAssertTrue(app.staticTexts["Well done"].waitForExistence(timeout: 10), app.debugDescription)
        app.buttons["Close"].tap()
        goBack()

        open("Smart alarm")
        keepScreenshot("alarm")
        goBack()

        open("Automations")
        app.buttons["Add a rule"].tap()
        XCTAssertTrue(app.buttons["Save"].waitForExistence(timeout: 10))
        keepScreenshot("rule")
        app.buttons["Cancel"].tap()
        keepScreenshot("automations")
        XCTAssertFalse(app.alerts.firstMatch.exists)
    }

    func testGlasses() {
        app.launch()
        waitForSync()
        app.tabBars.buttons["Tools"].tap()

        open("Teleprompter")
        app.buttons["Connect to Frame"].tap()
        XCTAssertTrue(element("CONTAINS", "Connected").waitForExistence(timeout: 5), app.debugDescription)
        app.buttons["Welcome talk"].firstMatch.tap()
        let preview = app.descendants(matching: .any)["glasses-preview"].firstMatch
        XCTAssertTrue(preview.waitForExistence(timeout: 10))
        keepScreenshot("script")
        app.buttons["Start"].tap()
        XCTAssertTrue(app.buttons["End"].waitForExistence(timeout: 10))
        XCTAssertTrue(preview.label.contains("Good evening"), preview.label)
        // The simulated ring is tapped twice every few seconds.
        let turned = expectation(for: NSPredicate(format: "label CONTAINS '2 of '"), evaluatedWith: preview)
        wait(for: [turned], timeout: 30)
        keepScreenshot("teleprompter")
        app.buttons["End"].tap()
        goBack()
        goBack()

        XCUIDevice.shared.location = XCUILocation(location: CLLocation(latitude: 37.3318, longitude: -122.0296))
        open("Directions")
        let allow = XCUIApplication(bundleIdentifier: "com.apple.springboard").buttons["Allow While Using App"]
        if allow.waitForExistence(timeout: 10) { allow.tap() }
        let search = app.textFields["Where to?"]
        XCTAssertTrue(search.waitForExistence(timeout: 10))
        // Taps would hide the directions.
        app.switches["Control with the ring"].switches.firstMatch.tap()
        search.tap()
        search.typeText("Apple Park Visitor Center\n")
        let place = app.buttons["place"].firstMatch
        // Apple's servers do not always answer the first time.
        for _ in 0..<3 where !place.waitForExistence(timeout: 20) {
            search.tap()
            search.typeText("\n")
        }
        XCTAssertTrue(place.exists, app.debugDescription)
        place.tap()
        let start = app.buttons["Start"]
        XCTAssertTrue(start.waitForExistence(timeout: 10))
        let ready = expectation(for: NSPredicate(format: "isEnabled == true"), evaluatedWith: start)
        wait(for: [ready], timeout: 60)
        start.tap()
        let guided = expectation(for: NSPredicate(format: "label CONTAINS 'to go'"), evaluatedWith: preview)
        wait(for: [guided], timeout: 30)
        // Time for the map to load.
        sleep(5)
        // A little further along the way.
        XCUIDevice.shared.location = XCUILocation(location: CLLocation(latitude: 37.3310, longitude: -122.02966))
        sleep(3)
        XCTAssertTrue(preview.label.contains("to go"), preview.label)
        keepScreenshot("directions")
        app.buttons["Stop"].tap()
        XCTAssertTrue(start.waitForExistence(timeout: 10))
        XCTAssertFalse(app.alerts.firstMatch.exists)
    }

    private func open(_ tool: String) {
        let row = app.descendants(matching: .any)["tool-\(tool)"].firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 10), app.debugDescription)
        row.tap()
        XCTAssertTrue(app.navigationBars[tool].waitForExistence(timeout: 10), app.debugDescription)
    }

    private func goBack() {
        app.navigationBars.buttons.firstMatch.tap()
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
