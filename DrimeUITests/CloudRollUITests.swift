import XCTest

final class CloudRollUITests: XCTestCase {
    @MainActor
    func testFullPhotosAccessLoadsSeededLibrary() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["--seed-permission-test-photo"]
        app.launch()
        app.resetAuthorizationStatus(for: .photos)
        if app.state != .notRunning { app.terminate() }
        app.launch()

        let request = app.buttons["Allow Photos Access"]
        XCTAssertTrue(request.waitForExistence(timeout: 15))
        request.tap()

        let system = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let label = NSPredicate(format: "label IN %@", [
            "Allow Full Access", "Allow Access to All Photos", "Allow All Photos", "Allow Access", "Allow"
        ])
        let systemAllow = system.buttons.matching(label).firstMatch
        let appAllow = app.alerts.buttons.matching(label).firstMatch
        let select = app.buttons["Select"]
        let response = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            systemAllow.exists || appAllow.exists || (select.exists && select.isEnabled)
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [response], timeout: 25), .completed, app.debugDescription)
        if systemAllow.exists { systemAllow.tap() }
        else if appAllow.exists { appAllow.tap() }

        assertPhotoSelectionAvailable(in: app)
        let backup = app.tabBars.buttons["Backup"]
        XCTAssertTrue(backup.isHittable)
        backup.tap()
        XCTAssertTrue(app.secureTextFields["drimeToken"].waitForExistence(timeout: 10))

        // Exercise the first launch with permission already granted, too.
        app.terminate()
        app.launch()
        assertPhotoSelectionAvailable(in: app)
    }

    @MainActor
    private func assertPhotoSelectionAvailable(in app: XCUIApplication) {
        let select = app.buttons["Select"]
        let enabled = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND enabled == true"), object: select)
        let result = XCTWaiter.wait(for: [enabled], timeout: 25)
        XCTAssertEqual(result, .completed, app.debugDescription)
        select.tap()
        XCTAssertTrue(app.buttons["Done"].waitForExistence(timeout: 5))
        app.buttons["Done"].tap()
    }

    @MainActor
    func testSyntheticPhotoOpensNativeViewer() {
        let app = XCUIApplication()
        app.launchArguments = ["--synthetic-photo-library"]
        app.launch()
        let photo = app.descendants(matching: .any)["synthetic-photo"].firstMatch
        XCTAssertTrue(photo.waitForExistence(timeout: 10))
        photo.tap()
        XCTAssertTrue(app.buttons["Done"].waitForExistence(timeout: 5))
        app.buttons["Done"].tap()
        XCTAssertTrue(photo.waitForExistence(timeout: 5))
    }

    @MainActor
    func testLibrarySettingsAndLockedHidden() {
        let app = XCUIApplication()
        app.launchArguments = ["--synthetic-empty-library"]
        app.launch()
        XCTAssertTrue(app.staticTexts["No Photos to Show"].waitForExistence(timeout: 10))
        app.tabBars.buttons["Backup"].tap()
        XCTAssertTrue(app.secureTextFields["drimeToken"].exists)
        XCTAssertTrue(app.buttons["Test Connection and Connect"].exists)
        app.tabBars.buttons["Collections"].tap()
        app.buttons["Hidden"].tap()
        XCTAssertTrue(app.buttons["Unlock With Biometrics"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Recover Vault"].exists)
        XCTAssertFalse(app.staticTexts["Archived Items"].exists)
        XCTAssertFalse(app.buttons["Import From System Picker"].exists)
    }
}
