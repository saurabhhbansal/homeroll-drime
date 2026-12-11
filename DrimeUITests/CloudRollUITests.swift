import XCTest

final class CloudRollUITests: XCTestCase {
    @MainActor
    func testUpstreamLoginShowsHomeRollFields() {
        let app = XCUIApplication()
        app.launch()
        XCTAssertTrue(app.staticTexts["HomeRoll"].waitForExistence(timeout: 15))
        XCTAssertEqual(app.textFields.count, 2)
        XCTAssertTrue(app.secureTextFields.firstMatch.exists)
    }

    @MainActor
    func testNativeHomeRollShellAndPhotosAccess() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["--seed-permission-test-photo"]
        app.launch()
        app.resetAuthorizationStatus(for: .photos)
        if app.state != .notRunning { app.terminate() }
        app.launchEnvironment["FOTOS_TEST_ASK_PHOTOS"] = "1"
        app.launch()

        let system = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let label = NSPredicate(format: "label IN %@", [
            "Allow Full Access", "Allow Access to All Photos", "Allow All Photos", "Allow Access", "Allow"
        ])
        let systemAllow = system.buttons.matching(label).firstMatch
        let appAllow = app.alerts.buttons.matching(label).firstMatch
        let photoCell = app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH %@ OR label BEGINSWITH %@", "Photo,", "Foto,")).firstMatch
        let response = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            systemAllow.exists || appAllow.exists || photoCell.exists
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [response], timeout: 25), .completed, app.debugDescription)
        if systemAllow.exists { systemAllow.tap() }
        else if appAllow.exists { appAllow.tap() }
        XCTAssertTrue(photoCell.waitForExistence(timeout: 30), app.debugDescription)

        app.terminate()
        app.launch()
        XCTAssertTrue(photoCell.waitForExistence(timeout: 30), app.debugDescription)
        let grid = XCTAttachment(screenshot: app.screenshot())
        grid.name = "HomeRoll Library"
        grid.lifetime = .keepAlways
        add(grid)
    }
}
