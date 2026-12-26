import XCTest

/// Part of `WorkTests`: it needs photos and leaves the library as it was, after `SmokeTests`, whose first steps need it untouched.
extension WorkTests {
    /// Two more copies of a photo are found; nothing goes without iOS' question, and one copy with the album and the favorite stays.
    @MainActor
    func testDuplicatesAreMerged() throws {
        let file = "/tmp/hr-duplicates.json"
        try? FileManager.default.removeItem(atPath: file)
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard"), app = XCUIApplication()
        func tap(_ q: [XCUIElement], _ timeout: TimeInterval = 15) -> Bool {
            let end = Date().addingTimeInterval(timeout)
            while Date() < end {
                if let e = q.first(where: { $0.exists && $0.isHittable }) { e.tap(); return true }
                usleep(250_000)
            }
            return false
        }
        func shot(_ name: String) {
            try? FileManager.default.createDirectory(atPath: "/tmp/hr-shots", withIntermediateDirectories: true)
            try? XCUIScreen.main.screenshot().pngRepresentation.write(to: URL(fileURLWithPath: "/tmp/hr-shots/\(name).png"))
        }
        app.launchArguments = ["-pinned", "duplicates"]
        app.launchEnvironment = ["HR_TEST_DUPLICATES": "1"]
        app.launch()
        _ = tap(["Allow Full Access", "Allow Access to All Photos"].map { springboard.buttons[$0] }, 4)
        _ = tap([app.buttons["Not now"], app.buttons["Not Now"]], 4)
        XCTAssertTrue(tap([app.tabBars.buttons["Collections"], app.buttons["Collections"]]))
        XCTAssertTrue(tap([app.buttons["pin.duplicates"]]))
        let merge = app.buttons["duplicates.merge"].firstMatch
        XCTAssertTrue(merge.waitForExistence(timeout: 60), "The copies are found")
        shot("23-duplicates")
        for answer in [["Don’t Allow", "Don't Allow", "Cancel"], ["Delete"]] {
            XCTAssertTrue(tap([merge]))
            XCTAssertTrue(tap([app.buttons.matching(NSPredicate(format: "label == 'Merge' AND identifier != 'duplicates.merge'")).firstMatch]))
            let buttons = answer.flatMap { [springboard.alerts.buttons[$0], app.alerts.buttons[$0], springboard.buttons[$0]] }
            XCTAssertTrue(tap(buttons, 40), "iOS asks before anything is deleted")
            if answer != ["Delete"] {
                sleep(2)
                XCTAssertTrue(merge.exists, "Declined: the group stays")
                XCTAssertFalse(FileManager.default.fileExists(atPath: file))
            }
        }
        XCTAssertTrue(app.staticTexts["No Duplicates"].waitForExistence(timeout: 20))
        shot("23-duplicates-merged")
        let d = try XCTUnwrap(FileManager.default.contents(atPath: file).flatMap { try JSONSerialization.jsonObject(with: $0) as? [String: Any] })
        XCTAssertEqual(d["favorite"] as? Bool, true)
        XCTAssertEqual(d["album"] as? Bool, true, "The kept copy is in the album of the other one")
        XCTAssertEqual(d["gone"] as? Int, 2)
        XCTAssertEqual(d["left"] as? Int, 0)
    }
}
