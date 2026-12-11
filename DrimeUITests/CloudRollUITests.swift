import XCTest

final class CloudRollUITests: XCTestCase {
    @MainActor
    func testFullPhotosAccessLoadsSeededLibrary() {
        let app = XCUIApplication()
        app.launch()
        app.resetAuthorizationStatus(for: .photos)
        if app.state != .notRunning { app.terminate() }
        app.launch()

        let request = app.buttons["Allow Photos Access"]
        XCTAssertTrue(request.waitForExistence(timeout: 15))
        request.tap()

        let system = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let allow = system.buttons.matching(NSPredicate(
            format: "label CONTAINS[c] %@ OR label CONTAINS[c] %@",
            "Full Access", "All Photos"
        )).firstMatch
        XCTAssertTrue(allow.waitForExistence(timeout: 15))
        allow.tap()

        let grid = app.collectionViews["libraryGrid"]
        XCTAssertTrue(grid.waitForExistence(timeout: 30))
        XCTAssertTrue(grid.cells.firstMatch.waitForExistence(timeout: 10))
        let backup = app.tabBars.buttons["Backup"]
        XCTAssertTrue(backup.isHittable)
        backup.tap()
        XCTAssertTrue(app.secureTextFields["drimeToken"].waitForExistence(timeout: 10))

        // Exercise the first launch with permission already granted, too.
        app.terminate()
        app.launch()
        XCTAssertTrue(grid.waitForExistence(timeout: 30))
        XCTAssertTrue(grid.cells.firstMatch.waitForExistence(timeout: 10))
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
