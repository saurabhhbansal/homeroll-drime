import XCTest

/// Walks through the app like a person on a simulator with sample photos and saves screenshots to /tmp/hr-shots
/// (printed by the smoke-test workflow). No Drime account involved.
final class SmokeTests: XCTestCase {
    private let dir = "/tmp/hr-shots"

    private func shot(_ name: String) {
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        try? XCUIScreen.main.screenshot().pngRepresentation.write(to: URL(fileURLWithPath: "\(dir)/\(name).png"))
    }

    private func tapFirst(_ q: [XCUIElement], timeout: TimeInterval = 5) -> Bool {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end {
            if let e = q.first(where: { $0.exists && $0.isHittable }) { e.tap(); return true }
            usleep(250_000)
        }
        return false
    }

    func testWalkthrough() throws {
        let app = XCUIApplication()
        app.launch()
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        _ = tapFirst(["Allow Full Access", "Allow Access to All Photos", "Allow"].map { springboard.buttons[$0] }, timeout: 15)
        sleep(2)
        shot("1-setup")
        _ = tapFirst([app.buttons["Not now"]], timeout: 10)
        sleep(5)
        shot("2-library")
        do {
            // grid tiles are accessibility images, not cells: tap the middle tile of the second row
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.32)).tap()
            usleep(120_000)
            shot("3-opening")
            sleep(3)
            shot("4-viewer")
            // Info like Photos: swiping up raises it inline below the photo; ⓘ closes it again
            app.swipeUp()
            sleep(2)
            shot("4a-info")
            _ = tapFirst([app.buttons["Info"]], timeout: 3)
            sleep(1)
            if tapFirst([app.buttons["Edit"], app.buttons["Bearbeiten"]], timeout: 5) {
                sleep(4)
                shot("5-editor")
                // Auto (magic wand), then Done (✓): saved into Photos as an edit of the same photo
                app.coordinate(withNormalizedOffset: CGVector(dx: 0.23, dy: 0.775)).tap()
                sleep(1)
                app.coordinate(withNormalizedOffset: CGVector(dx: 0.48, dy: 0.775)).tap()   // selected tool is centred; tapping it switches Auto on
                sleep(2)
                shot("5a-auto")
                app.coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.105)).tap()
                sleep(3)
                shot("5b-saving")
                _ = tapFirst(["Modify", "Allow", "Ändern"].map { springboard.buttons[$0] }, timeout: 4)
                sleep(4)
                shot("5c-saved")
            }
            app.swipeDown(velocity: .fast)
            usleep(150_000)
            shot("6-closing")
            sleep(2)
            shot("7-back")
        }
        _ = tapFirst([app.buttons["Years"], app.buttons["Jahre"]], timeout: 3)
        sleep(2)
        shot("8-years")

        // On-device search: the seeded receipt is found by the text in it, and under Receipts
        sleep(100)  // analysis of the sample photos (the simulator has no Neural Engine: a few seconds per photo)
        if tapFirst([app.buttons["Search"], app.buttons["Suche"], app.buttons["Suchen"]], timeout: 5) {
            sleep(2)
            let field = app.searchFields.firstMatch.exists ? app.searchFields.firstMatch : app.textFields.firstMatch
            if field.waitForExistence(timeout: 5) {
                field.tap()
                _ = tapFirst([app.buttons["Continue"]], timeout: 2)   // keyboard tip
                field.typeText("grand total")
                sleep(15)
                shot("9-search-text")
                field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 12))
                field.typeText("receipt")
                sleep(10)
                shot("9b-search-receipt")
            }
        }
    }
}
