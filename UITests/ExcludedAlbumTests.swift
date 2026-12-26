import XCTest

/// Part of `WorkTests`: it needs photos and leaves the library as it was, after `SmokeTests`, whose first steps need it untouched.
extension WorkTests {
    /// The photos of an excluded album leave All Photos at once and stay away after a new start; the album keeps them, and
    /// switching the option off brings them back.
    @MainActor
    func testExcludedAlbumLeavesAllPhotos() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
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
        /// The number under "Library", once it has been the same for two seconds
        func items() -> Int? {
            let line = app.staticTexts["library.subtitle"]
            var last: Int?, since = Date()
            let end = Date().addingTimeInterval(60)
            while Date() < end {
                let label = line.exists ? line.label : ""
                let n = label.hasSuffix("Items") ? Int(label.filter(\.isNumber)) : nil
                if n != last { last = n; since = Date() } else if n != nil, Date().timeIntervalSince(since) > 2 { return n }
                usleep(250_000)
            }
            return nil
        }
        func library() { XCTAssertTrue(tap([app.tabBars.buttons["Library"], app.buttons["Library"]])) }
        /// Collections, then the page of all albums, then the album (the tab may still show it)
        func openAlbum() {
            XCTAssertTrue(tap([app.tabBars.buttons["Collections"], app.buttons["Collections"]]))
            if app.buttons["album.more"].waitForExistence(timeout: 3) { return }
            XCTAssertTrue(tap([app.buttons["section.albums"]]))
            XCTAssertTrue(tap([app.buttons.matching(NSPredicate(format: "identifier == 'album.tile' AND label CONTAINS 'Receipts'")).firstMatch]))
            XCTAssertTrue(app.buttons["album.more"].waitForExistence(timeout: 10))
        }
        func toggle() {
            XCTAssertTrue(tap([app.buttons["album.more"]]))
            let option = app.descendants(matching: .any).matching(NSPredicate(format: "label == 'Exclude from All Photos'")).firstMatch
            XCTAssertTrue(option.waitForExistence(timeout: 5), "an album offers the option")
            shot("24-exclude-menu")
            option.tap()
        }
        func start(sample: Bool) {
            // without the analysis: while it runs, its progress stands under "Library" in place of the number
            app.launchArguments = ["-backup.consented", "YES", "-analysis.enabled", "<false/>"]
            app.launchEnvironment = sample ? ["HR_TEST_EXCLUDED": "1"] : [:]
            app.launch()
            _ = tap([app.buttons["Not now"], app.buttons["Not Now"]], 4)
        }

        start(sample: true)
        let all = try XCTUnwrap(items(), "the number of items under Library")
        openAlbum()
        toggle()
        let count = app.staticTexts["collection.count"].firstMatch
        XCTAssertTrue(count.waitForExistence(timeout: 10) && count.label.contains("3"), "the album keeps its photos: \(count.label)")
        library()
        XCTAssertEqual(items(), all - 3, "All Photos without the album's three photos")
        shot("24-excluded-library")
        app.terminate()

        start(sample: false)
        XCTAssertEqual(items(), all - 3, "still left out after a new start")
        openAlbum()
        toggle()
        library()
        XCTAssertEqual(items(), all, "switched off, the photos are back")
        app.terminate()
    }
}
