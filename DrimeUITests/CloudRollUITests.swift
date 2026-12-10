import XCTest

final class CloudRollUITests: XCTestCase {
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
